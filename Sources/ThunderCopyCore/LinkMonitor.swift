import Foundation
import IOKit
import Network
import SystemConfiguration

/// What this Mac offers for reaching another one.
public struct LinkSnapshot: Hashable, Sendable {
    public var thunderboltPorts: [String] = []
    /// Interfaces that carry IP traffic for the Thunderbolt ports (macOS bridges them by default).
    public var thunderboltBridges: [String] = []
    /// A Thunderbolt link is up: a cable to another Thunderbolt device is connected.
    public var cableConnected = false
    /// A Thunderbolt controller has a physical link, even if it isn't one that carries IP.
    public var physicalLinkUp = false
    /// The user has denied Local Network access (or hasn't answered yet).
    public var localNetworkDenied = false
    /// Some interface can carry traffic to other devices.
    public var networkAvailable = false

    public var hasThunderbolt: Bool { !thunderboltPorts.isEmpty || !thunderboltBridges.isEmpty }

    /// Interfaces that count as "the Thunderbolt link" for pinning and labelling.
    public var thunderboltInterfaces: [String] { thunderboltBridges + thunderboltPorts }

    public init() {}
}

public enum LinkKind: String, Hashable, Sendable {
    case thunderbolt
    case wifi
    case ethernet
    case other

    public var label: String {
        switch self {
        case .thunderbolt: return "Thunderbolt"
        case .wifi: return "Wi-Fi"
        case .ethernet: return "Ethernet"
        case .other: return "Local network"
        }
    }
}

/// Identifies Thunderbolt ports, the bridge that groups them, and whether a
/// cable link is up. Three public sources are combined because no single one
/// answers the question:
///   - IOKit: which network interfaces belong to Thunderbolt ports
///   - ifconfig: which of those a bridge groups (SystemConfiguration has no API for this)
///   - SystemConfiguration's dynamic store: whether each interface's link is active
public final class LinkMonitor: @unchecked Sendable {
    public typealias Handler = @Sendable (LinkSnapshot) -> Void

    public private(set) var snapshot = LinkSnapshot()
    public var handler: Handler?
    /// Treat this interface as the Thunderbolt link. For testing on one Mac.
    public var interfaceOverride: String?

    private let lock = NSLock()
    private let store = SCDynamicStoreCreate(nil, "app.thundercopy.link" as CFString, nil, nil)
    private var timer: DispatchSourceTimer?
    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "app.thundercopy.path")
    private var pathAvailable = false
    private var pathDenied = false
    private var cachedPorts: [String] = []
    private var cachedPortsAt = -TimeInterval.greatestFiniteMagnitude
    private var cachedBridges: [String] = []
    private var cachedBridgesAt = -TimeInterval.greatestFiniteMagnitude

    public init() {}

    public func start(interval: TimeInterval = 2) {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let denied: Bool
            if #available(macOS 11.0, *) { denied = path.unsatisfiedReason == .localNetworkDenied }
            else { denied = false }
            self.notePath(available: path.status == .satisfied, denied: denied)
        }
        pathMonitor.start(queue: pathQueue)
        refresh()
        let timer = DispatchSource.makeTimerSource(queue: pathQueue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in self?.refresh() }
        timer.resume()
        lock.lock()
        self.timer?.cancel()
        self.timer = timer
        lock.unlock()
    }

    public func stop() {
        pathMonitor.cancel()
        lock.lock()
        timer?.cancel()
        timer = nil
        lock.unlock()
    }

    public func isThunderbolt(_ interfaceName: String) -> Bool {
        snapshot.thunderboltInterfaces.contains(interfaceName)
    }

    public func kind(of interface: NWInterface) -> LinkKind {
        if isThunderbolt(interface.name) { return .thunderbolt }
        switch interface.type {
        case .wifi: return .wifi
        case .wiredEthernet: return .ethernet
        default: return .other
        }
    }

    public func refresh() {
        if let override = interfaceOverride {
            // Testing: one named interface plays the Thunderbolt bridge.
            let active = linkActive(override)
            var standIn = LinkSnapshot()
            standIn.thunderboltBridges = [override]
            standIn.cableConnected = active
            standIn.physicalLinkUp = active
            standIn.localNetworkDenied = pathDeniedSnapshot()
            standIn.networkAvailable = pathAvailableSnapshot()
            publish(standIn)
            return
        }
        let now = uptime()
        lock.lock()
        if now - cachedPortsAt > 30 {
            lock.unlock()
            let ports = Self.thunderboltPortInterfaces()
            lock.lock()
            cachedPorts = ports
            cachedPortsAt = now
        }
        if now - cachedBridgesAt > 60 {
            let ports = cachedPorts
            lock.unlock()
            let bridges = Self.bridges(containingAnyOf: ports)
            lock.lock()
            cachedBridges = bridges
            cachedBridgesAt = now
        }
        let ports = cachedPorts
        let bridges = cachedBridges
        let available = pathAvailable
        let denied = pathDenied
        lock.unlock()

        var next = LinkSnapshot()
        next.thunderboltPorts = ports
        next.thunderboltBridges = bridges
        next.cableConnected = (ports + bridges).contains { linkActive($0) }
        next.physicalLinkUp = Self.anyThunderboltPhysicalLinkUp()
        next.localNetworkDenied = denied
        next.networkAvailable = available
        publish(next)
    }

    private func notePath(available: Bool? = nil, denied: Bool? = nil) {
        lock.lock()
        if let available { pathAvailable = available }
        if let denied { pathDenied = denied }
        lock.unlock()
        refresh()
    }

    private func pathAvailableSnapshot() -> Bool { lock.lock(); defer { lock.unlock() }; return pathAvailable }
    private func pathDeniedSnapshot() -> Bool { lock.lock(); defer { lock.unlock() }; return pathDenied }

    private func publish(_ next: LinkSnapshot) {
        lock.lock()
        let changed = next != snapshot
        snapshot = next
        let handler = self.handler
        lock.unlock()
        if changed { handler?(next) }
    }

    /// `State:/Network/Interface/<name>/Link` -> { Active: bool }, as System Settings shows it.
    private func linkActive(_ name: String) -> Bool {
        guard let store,
              let value = SCDynamicStoreCopyValue(store, "State:/Network/Interface/\(name)/Link" as CFString) as? [String: Any],
              let active = value["Active"] as? Bool else { return false }
        return active
    }

    /// Network interfaces that hang off an Apple Thunderbolt IP port.
    static func thunderboltPortInterfaces() -> [String] {
        let classes = ["AppleThunderboltIPPort", "IOThunderboltIPPort", "AppleThunderboltIPService", "IOThunderboltIPService"]
        var found = Set<String>()
        for cls in classes {
            var iterator = io_iterator_t()
            guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(cls), &iterator) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(iterator) }
            while true {
                let service = IOIteratorNext(iterator)
                guard service != IO_OBJECT_NULL else { break }
                defer { IOObjectRelease(service) }
                for node in descendants(of: service, depth: 3) {
                    defer { IOObjectRelease(node) }
                    if let name = registryProperty(node, "BSD Name") as? String { found.insert(name) }
                }
            }
        }
        return found.sorted()
    }

    /// Children and grandchildren. Caller owns the returned objects.
    private static func descendants(of entry: io_object_t, depth: Int) -> [io_object_t] {
        var result: [io_object_t] = []
        var frontier = [entry]
        for _ in 0..<depth {
            var next: [io_object_t] = []
            for node in frontier {
                var iterator = io_iterator_t()
                guard IORegistryEntryGetChildIterator(node, kIOServicePlane, &iterator) == KERN_SUCCESS else { continue }
                defer { IOObjectRelease(iterator) }
                while true {
                    let child = IOIteratorNext(iterator)
                    guard child != IO_OBJECT_NULL else { break }
                    result.append(child)
                    next.append(child)
                }
            }
            frontier = next
        }
        return result
    }

    private static func registryProperty(_ entry: io_object_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    /// A Thunderbolt controller port with a physical link. "Current Link Speed" is 0 when nothing is attached.
    static func anyThunderboltPhysicalLinkUp() -> Bool {
        var iterator = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOThunderboltPort"), &iterator) == KERN_SUCCESS else {
            return false
        }
        defer { IOObjectRelease(iterator) }
        while true {
            let port = IOIteratorNext(iterator)
            guard port != IO_OBJECT_NULL else { break }
            defer { IOObjectRelease(port) }
            if let speed = registryProperty(port, "Current Link Speed") as? Int, speed > 0 { return true }
        }
        return false
    }

    /// Bridges (by BSD name) that group at least one of `members`.
    static func bridges(containingAnyOf members: [String]) -> [String] {
        guard !members.isEmpty else { return [] }
        let bridges = (SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []).filter {
            (SCNetworkInterfaceGetInterfaceType($0) as String?) == "Bridge"
        }
        return bridges.compactMap { bridge in
            guard let name = SCNetworkInterfaceGetBSDName(bridge) as String?,
                  let output = Self.ifconfig(name), Self.members(ofBridge: output).contains(where: { members.contains($0) }) else { return nil }
            return name
        }
    }

    private static func ifconfig(_ interface: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/sbin/ifconfig")
        process.arguments = [interface]
        let pipe = Pipe()
        process.standardOutput = pipe
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(data: data, encoding: .utf8)
    }

    /// Lines like "member: en1 flags=3<LEARNING,DISCOVER>".
    static func members(ofBridge output: String) -> [String] {
        output.split(separator: "\n").compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("member: ") else { return nil }
            return trimmed.dropFirst("member: ".count).split(separator: " ").first.map(String.init)
        }
    }
}
