import CryptoKit
import Darwin
import Foundation
import Testing
@testable import ThunderCopyCore

/// One Mac, as far as the engine is concerned: a coordinator with its own
/// identity, trust store and receive folder, talking over loopback.
/// Every temporary directory a test makes, removed when the test process exits. A suite's
/// deinit isn't guaranteed to run before exit, and without this each run left about a
/// gigabyte of half-finished transfers behind in the temp folder.
private let testScratch = TestScratch()

private final class TestScratch: @unchecked Sendable {
    private let lock = NSLock()
    private var directories: [URL] = []

    init() {
        atexit { testScratch.removeAll() }
    }

    func track(_ url: URL) {
        lock.lock()
        directories.append(url)
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        let pending = directories
        directories = []
        lock.unlock()
        for url in pending { try? FileManager.default.removeItem(at: url) }
    }
}

final class Node {
    let coordinator: Coordinator
    let dataDirectory: URL
    let destination: URL
    let name: String
    private let lock = NSLock()
    private var storedOutcomes: [String: ReceiveOutcome] = [:]
    private var storedStarts: [String: ReceiveStart] = [:]
    var onOffer: ((IncomingOffer) -> ConsentDecision)?
    var onProgress: ((ProgressTracker.Snapshot) -> Void)?

    init(name: String, port: UInt16, knows peers: [DirectPeer], root: URL) throws {
        self.name = name
        dataDirectory = root.appendingPathComponent("\(name)-data", isDirectory: true)
        destination = root.appendingPathComponent("\(name)-inbox", isDirectory: true)
        var configuration = Coordinator.Configuration(dataDirectory: dataDirectory, deviceName: name, listenPort: port)
        configuration.restrictToLoopback = true
        configuration.advertise = false
        configuration.directPeers = peers
        configuration.defaultDestination = destination
        configuration.linkMonitoring = false
        coordinator = try Coordinator(configuration: configuration)
        coordinator.consent = { [weak self] offer in
            guard let self else { return .decline(.noAnswer) }
            return self.onOffer?(offer) ?? .accept(destination: self.destination)
        }
        coordinator.onReceiveStarted = { [weak self] start in
            guard let self else { return }
            self.lock.lock(); self.storedStarts[start.transferID] = start; self.lock.unlock()
            start.reporter.observe { [weak self] snapshot in self?.onProgress?(snapshot) }
        }
        coordinator.onReceiveFinished = { [weak self] id, outcome in
            guard let self else { return }
            self.lock.lock(); self.storedOutcomes[id] = outcome; self.lock.unlock()
        }
    }

    func start() throws { try coordinator.start() }

    var outcomes: [String: ReceiveOutcome] { lock.lock(); defer { lock.unlock() }; return storedOutcomes }
    var starts: [String: ReceiveStart] { lock.lock(); defer { lock.unlock() }; return storedStarts }
}

enum TestSupport {
    /// A port nothing is using right now.
    static func freePort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { throw TransferError.connectionFailed("couldn't reserve a test port: \(String(cString: strerror(errno)))") }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        return UInt16(bigEndian: address.sin_port)
    }

    static func temporaryDirectory(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("thundercopy-tests-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        testScratch.track(url)
        return url
    }

    static func pair(root: URL) throws -> (Node, Node) {
        let portA = try freePort(), portB = try freePort()
        let a = try Node(name: "A", port: portA, knows: [DirectPeer(name: "B", host: "127.0.0.1", port: portB)], root: root)
        let b = try Node(name: "B", port: portB, knows: [DirectPeer(name: "A", host: "127.0.0.1", port: portA)], root: root)
        try a.start()
        try b.start()
        return (a, b)
    }

    /// A folder with the awkward cases: nesting, an empty file, a link, extended attributes, permissions.
    static func sampleTree(at url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.appendingPathComponent("Photos/2024"), withIntermediateDirectories: true)
        try fm.createDirectory(at: url.appendingPathComponent("Photos/empty folder"), withIntermediateDirectories: true)
        try Data(repeating: 0xAB, count: 1_100_000).write(to: url.appendingPathComponent("Photos/2024/big.bin"))
        try Data("héllo wörld\n".utf8).write(to: url.appendingPathComponent("Photos/2024/notes.txt"))
        try Data().write(to: url.appendingPathComponent("Photos/empty.txt"))
        try Data("top".utf8).write(to: url.appendingPathComponent("top.txt"))
        try fm.createSymbolicLink(at: url.appendingPathComponent("Photos/latest"),
                                  withDestinationURL: url.appendingPathComponent("Photos/2024/big.bin"))

        let noted = url.appendingPathComponent("Photos/2024/notes.txt").path
        let tag = Array("Blue\n".utf8)
        guard setxattr(noted, "com.apple.metadata:_kMDItemUserTags", tag, tag.count, 0, 0) == 0 else {
            throw TransferError.writeFailed("couldn't attach a test tag")
        }
        try fm.setAttributes([.posixPermissions: 0o600, .modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: noted)
        try fm.setAttributes([.posixPermissions: 0o750], ofItemAtPath: url.appendingPathComponent("Photos/2024").path)
    }

    /// Polls until `condition` holds; records a failure if it never does.
    static func waitUpTo(_ seconds: TimeInterval = 20, _ description: String, until condition: () -> Bool) async throws {
        let deadline = uptime() + seconds
        while uptime() < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        Issue.record("timed out waiting for \(description)")
    }

    static func digest(of url: URL) throws -> Data {
        Data(SHA256.hash(data: try Data(contentsOf: url)))
    }

    static func sha256(_ text: String) -> Data { Data(SHA256.hash(data: Data(text.utf8))) }

    /// Every entry below `url`, as paths relative to it. Both sides are standardised
    /// first, because the enumerator may hand back `/private/var/...` for a `/var/...` root.
    static func everything(under url: URL) -> [String] {
        let root = (url.path as NSString).standardizingPath
        func relative(_ child: URL) -> String? {
            let path = (child.path as NSString).standardizingPath
            return path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : nil
        }
        return (FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .compactMap(relative).sorted()
    }
}

extension ReceiveOutcome {
    var isInterrupted: Bool { if case .interrupted = self { return true }; return false }
    var isCancelled: Bool { if case .cancelled = self { return true }; return false }
}

/// Runs `body` with a deadline so a hung connection fails one test instead of the whole run.
func within<T: Sendable>(_ seconds: TimeInterval = 60, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withTimeout(seconds, onTimeout: {}) { try await body() }
}
