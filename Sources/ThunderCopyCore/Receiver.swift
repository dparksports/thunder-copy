import CryptoKit
import Darwin
import Foundation

/// On-disk record of a receive, so an interrupted transfer can continue.
/// One file lives under `<destination>/.thundercopy/pending/<transferID>.json`.
public struct PendingReceive: Codable, Sendable, Hashable {
    public struct Item: Codable, Sendable, Hashable {
        public var id: Int
        /// Where the item will end up, relative to the destination.
        public var target: [String]
        public var kind: ItemKind
        public var size: UInt64
        /// Bytes written and verified so far (always a prefix of the file).
        public var done: UInt64
        public var finished: Bool
    }

    /// Changes when an interrupted receive is picked up again by a later offer.
    public var transferID: String
    public let manifestDigest: Data
    public let senderFingerprint: String
    public var senderName: String
    public let info: TransferInfo
    public var createdAt: Date
    public var items: [Item]
}

/// Reads and writes the pending records of one destination folder.
public final class ReceiveStateStore: @unchecked Sendable {
    public static let stateFolder = ".thundercopy"

    public let destination: URL
    private var directory: URL { destination.appendingPathComponent("\(Self.stateFolder)/pending", isDirectory: true) }
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(destination: URL) {
        self.destination = destination
    }

    public func url(for target: [String]) -> URL {
        target.reduce(destination) { $0.appendingPathComponent($1, isDirectory: false) }
    }

    public func all() -> [PendingReceive] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return urls.compactMap { url in
            guard url.pathExtension == "json", let data = try? Data(contentsOf: url) else { return nil }
            return try? decoder.decode(PendingReceive.self, from: data)
        }
    }

    public func save(_ state: PendingReceive) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try encoder.encode(state).write(to: directory.appendingPathComponent("\(state.transferID).json"), options: [.atomic])
        } catch {
            // Without a saved record the transfer still works; it just can't resume after a restart.
        }
    }

    public func remove(_ transferID: String) {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("\(transferID).json"))
    }

    /// An earlier attempt at exactly this content from exactly this Mac.
    public func find(digest: Data, senderFingerprint: String) -> PendingReceive? {
        all().first { $0.manifestDigest == digest && $0.senderFingerprint == senderFingerprint }
    }

    public func partURL(for target: [String]) -> URL {
        URL(fileURLWithPath: url(for: target).path + FileIO.partSuffix)
    }

    /// Deletes unfinished partial files and their records. Returns how many records went.
    @discardableResult
    public func purgeExpired(olderThan age: TimeInterval, now: Date = Date()) -> Int {
        var removed = 0
        for state in all() where now.timeIntervalSince(state.createdAt) > age {
            abandon(state)
            removed += 1
        }
        return removed
    }

    /// Removes every unfinished partial file and the record.
    public func abandon(_ state: PendingReceive) {
        for item in state.items where !item.finished && item.kind == .file {
            try? FileManager.default.removeItem(at: partURL(for: item.target))
        }
        remove(state.transferID)
        tidyUp()
    }

    /// Removes the state folder once nothing is pending, so the destination is left as it was.
    public func tidyUp() {
        let fm = FileManager.default
        for folder in [directory, destination.appendingPathComponent(Self.stateFolder, isDirectory: true)] {
            if (try? fm.contentsOfDirectory(atPath: folder.path))?.isEmpty == true { try? fm.removeItem(at: folder) }
        }
    }
}

/// Runs one incoming transfer on the receiving Mac. Files are written under a
/// `.thundercopy-part` name and only take their final name after their
/// SHA-256 matches, so nothing in the destination is ever replaced or left half-written.
public final class ReceiveSession {
    public enum Fatal: Error, Sendable {
        case diskFull
        case cannotWrite(String)
    }

    private struct OpenFile {
        let index: Int
        let id: Int
        let fd: Int32
        var hasher = SHA256()
        var done: UInt64
        let header: ItemHeader
        let partPath: String
    }

    public let offer: Offer
    public let peer: PeerIdentity
    public private(set) var state: PendingReceive
    /// True when this offer continued an earlier, interrupted attempt.
    public let isResume: Bool
    public let destination: URL

    private let store: ReceiveStateStore
    private var current: OpenFile?
    private var results: [Int: ItemResult] = [:]
    /// Items that failed on this Mac; their remaining data is discarded.
    private var skipping = Set<Int>()
    private var folderFinishing: [(path: String, permissions: UInt16, modifiedNs: Int64)] = []
    private var lastSave = uptime()
    private let reporter: ProgressTracker?

    public static let chunkSize = 4 * 1024 * 1024

    private init(offer: Offer, peer: PeerIdentity, state: PendingReceive, store: ReceiveStateStore,
                 isResume: Bool, reporter: ProgressTracker?) {
        self.offer = offer
        self.peer = peer
        self.state = state
        self.store = store
        self.isResume = isResume
        self.destination = store.destination
        self.reporter = reporter
    }

    // MARK: Planning

    /// Rejects anything the engine shouldn't act on. Runs before the user is asked,
    /// so a malformed or hostile offer never reaches an Accept button.
    public static func validate(_ offer: Offer) throws {
        guard offer.protocolVersion == Handshake.protocolVersion else { throw TransferError.incompatibleVersion }
        guard !offer.items.isEmpty, offer.items.count <= 2_000_000 else {
            throw TransferError.protocolError("unreasonable item count")
        }
        // Paths come from the other Mac; nothing outside the destination may be reachable.
        for item in offer.items {
            guard !item.path.isEmpty, item.path.allSatisfy(FileIO.isSafeComponent) else { throw TransferError.protocolError("unsafe path") }
        }
    }

    /// Validates the offer and decides where everything goes. A retry of an
    /// earlier, interrupted transfer from the same Mac continues it instead of
    /// starting over, which is why the record is keyed by content and sender.
    public static func accept(_ offer: Offer, from peer: PeerIdentity, destination: URL,
                              reporter: ProgressTracker? = nil) throws -> ReceiveSession {
        try validate(offer)
        let store = ReceiveStateStore(destination: destination)
        if let earlier = store.find(digest: offer.manifestDigest, senderFingerprint: peer.fingerprint),
           earlier.items.count == offer.items.count,
           zip(earlier.items, offer.items).allSatisfy({ $0.id == $1.id && $0.kind == $1.kind && $0.size == $1.size }) {
            var state = earlier
            state.transferID = offer.transferID
            state.senderName = peer.name
            state.createdAt = Date()
            store.remove(earlier.transferID)
            store.save(state)
            let resumed = state.items.contains { $0.done > 0 || $0.finished }
            return ReceiveSession(offer: offer, peer: peer, state: state, store: store, isResume: resumed, reporter: reporter)
        }

        let state = try plan(offer: offer, peer: peer, store: store)
        store.save(state)
        return ReceiveSession(offer: offer, peer: peer, state: state, store: store, isResume: false, reporter: reporter)
    }

    private static func plan(offer: Offer, peer: PeerIdentity, store: ReceiveStateStore) throws -> PendingReceive {
        let fm = FileManager.default
        do { try fm.createDirectory(at: store.destination, withIntermediateDirectories: true) }
        catch { throw Fatal.cannotWrite(store.destination.lastPathComponent) }

        var targetByOfferedPath: [String: [String]] = [:]
        var items: [PendingReceive.Item] = []
        for item in offer.items {
            guard let last = item.path.last, item.path.count <= 1 || targetByOfferedPath[item.path.dropLast().joined(separator: "/")] != nil else {
                throw TransferError.protocolError("item before its folder")
            }
            let parent = item.path.count > 1 ? targetByOfferedPath[item.path.dropLast().joined(separator: "/")]! : []
            let parentURL = store.url(for: parent)
            let target: [String]

            if item.kind == .directory, let existing = try? FileIO.stat(parentURL.appendingPathComponent(last).path),
               FileIO.kind(of: existing) == .directory {
                // Copy into the folder that's already there. Nothing inside it is ever replaced.
                target = parent + [last]
            } else {
                let name = FileIO.availableName(in: parentURL, name: last) { name in
                    (try? FileIO.stat(parentURL.appendingPathComponent(name).path)) != nil
                }.first!
                let stalePart = parentURL.appendingPathComponent(name).path + FileIO.partSuffix
                // A partial file without a matching record is leftover incomplete data.
                if (try? FileIO.stat(stalePart)) != nil { try? fm.removeItem(atPath: stalePart) }
                target = parent + [name]
            }
            targetByOfferedPath[item.path.joined(separator: "/")] = target
            items.append(PendingReceive.Item(id: item.id, target: target, kind: item.kind, size: item.size, done: 0, finished: false))
        }
        return PendingReceive(transferID: offer.transferID, manifestDigest: offer.manifestDigest,
                              senderFingerprint: peer.fingerprint, senderName: peer.name, info: offer.info,
                              createdAt: Date(), items: items)
    }

    /// What the sender needs to know to continue: bytes already on disk, items already finished.
    public var acceptance: Acceptance {
        Acceptance(offsets: state.items.filter { $0.kind == .file && !$0.finished && $0.done > 0 }.map { ResumeOffset(id: $0.id, done: $0.done) },
                   completed: state.items.filter(\.finished).map(\.id))
    }

    /// Results recorded so far, in item order.
    public var resultsSoFar: [ItemResult] {
        results.values.sorted { $0.id < $1.id }
    }

    // MARK: Receiving

    public func beginItem(_ header: ItemHeader) throws {
        if current != nil { abandonOpen(reason: "interrupted") }
        guard let index = state.items.firstIndex(where: { $0.id == header.id }) else {
            throw TransferError.protocolError("unknown item \(header.id)")
        }
        guard state.items[index].kind == header.kind, state.items[index].size == header.size, !state.items[index].finished else {
            throw TransferError.protocolError("item \(header.id) doesn't match the offer")
        }
        let finalPath = store.url(for: state.items[index].target).path
        do {
            try FileManager.default.createDirectory(atPath: (finalPath as NSString).deletingLastPathComponent,
                                                    withIntermediateDirectories: true)
        } catch {
            throw Fatal.cannotWrite((finalPath as NSString).lastPathComponent)
        }

        switch header.kind {
        case .directory:
            do { try FileManager.default.createDirectory(atPath: finalPath, withIntermediateDirectories: true) }
            catch { throw Fatal.cannotWrite(header.id.description) }
            FileIO.writeXattrs(header.xattrs, toPath: finalPath)
            // Permissions and dates wait until the folder's contents are all in.
            folderFinishing.append((finalPath, header.permissions, header.modifiedNs))
            state.items[index].finished = true
            reporter?.itemFinished()

        case .symbolicLink:
            guard let linkTarget = header.symlinkTarget, !linkTarget.contains("\0"), symlink(linkTarget, finalPath) == 0 else {
                _ = try failItem(header.id, reason: "the link couldn't be created")
                return
            }
            FileIO.setModifiedTime(header.modifiedNs, atPath: finalPath)
            state.items[index].finished = true
            results[header.id] = ItemResult(id: header.id, outcome: .saved(path: state.items[index].target))
            reporter?.itemFinished()

        case .file:
            let partPath = finalPath + FileIO.partSuffix
            var done = min(state.items[index].done, header.size)
            // Read-write, not write-only: resuming has to re-read the earlier bytes
            // to fold them into the running digest.
            let fd = Darwin.open(partPath, O_RDWR | O_CREAT, 0o644)
            guard fd >= 0 else { throw mapError(errno) }
            var hasher = SHA256()
            if done == 0 {
                _ = ftruncate(fd, 0)
            } else {
                // Seed the running digest with the bytes from the earlier attempt. If they
                // can't all be read, start the file over rather than trust them.
                if !seed(&hasher, fd: fd, count: done) {
                    done = 0
                    hasher = SHA256()
                    _ = ftruncate(fd, 0)
                    state.items[index].done = 0
                }
            }
            if ProcessInfo.processInfo.environment["TC_DEBUG"] != nil {
                FileHandle.standardError.write(Data("TC_DEBUG: resuming item \(header.id) with done=\(done), part size=\((try? FileManager.default.attributesOfItem(atPath: partPath)[.size] as? NSNumber)?.int64Value ?? -1)\n".utf8))
            }
            current = OpenFile(index: index, id: header.id, fd: fd, hasher: hasher, done: done, header: header, partPath: partPath)
            reporter?.current(path: state.items[index].target)
        }
    }

    private func seed(_ hasher: inout SHA256, fd: Int32, count: UInt64) -> Bool {
        var buffer = [UInt8](repeating: 0, count: Self.chunkSize)
        var offset: UInt64 = 0
        while offset < count {
            let wanted = Int(min(UInt64(buffer.count), count - offset))
            let n = pread(fd, &buffer, wanted, off_t(offset))
            guard n > 0 else { return false }
            hasher.update(data: Data(buffer[0..<n]))
            offset += UInt64(n)
        }
        return offset == count
    }

    public func write(item id: Int, offset: UInt64, bytes: Data) throws {
        if skipping.contains(id) {
            reporter?.add(bytes: UInt64(bytes.count))
            return
        }
        guard let slot = current, slot.id == id else { throw TransferError.protocolError("data for an item that wasn't started") }
        guard offset == slot.done else {
            throw TransferError.protocolError("data arrived out of order (got offset \(offset), expected \(slot.done))")
        }
        guard offset + UInt64(bytes.count) <= slot.header.size else { throw TransferError.protocolError("more data than the file's size") }

        var written: UInt64 = 0
        var writeError: Int32 = 0
        bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            while written < bytes.count {
                let n = pwrite(slot.fd, raw.baseAddress! + Int(written), bytes.count - Int(written), off_t(offset + written))
                if n < 0 {
                    if errno == EINTR { continue }
                    writeError = errno
                    return
                }
                written += UInt64(n)
            }
        }

        if writeError != 0 {
            // One unwritable file doesn't stop the rest, unless the volume itself is out of room.
            let failure = mapError(writeError)
            _ = try failItem(id, reason: Self.describe(failure))
            skipping.insert(id)
            if case Fatal.diskFull = failure { throw failure }
            return
        }

        var updated = slot
        updated.hasher.update(data: bytes)
        updated.done += written
        current = updated
        state.items[updated.index].done = updated.done
        reporter?.add(bytes: written)
        persist(force: false)
    }

    /// Verifies the whole file against the sender's digest before it takes its final name.
    public func finishItem(_ digest: ItemDigest) throws {
        // Its failure was already recorded; the rest of its data was discarded.
        if skipping.contains(digest.id) { return }
        guard let slot = current, slot.id == digest.id, let index = state.items.firstIndex(where: { $0.id == digest.id }) else {
            throw TransferError.protocolError("digest for an item that wasn't started")
        }
        if slot.done != slot.header.size {
            _ = try failItem(digest.id, reason: "the file was incomplete")
            return
        }
        let computed = Data(slot.hasher.finalize())
        if computed != digest.sha256 {
            if ProcessInfo.processInfo.environment["TC_DEBUG"] != nil {
                FileHandle.standardError.write(Data("TC_DEBUG: digest mismatch item \(digest.id) done=\(slot.done) computed=\(computed.prefix(8).map { String(format: "%02x", $0) }.joined()) expected=\(digest.sha256.prefix(8).map { String(format: "%02x", $0) }.joined())\n".utf8))
            }
            _ = try failItem(digest.id, reason: "the file didn't verify against the sender's copy")
            return
        }
        _ = Darwin.close(slot.fd)
        current = nil

        FileIO.apply(FileMetadata(kind: .file, size: slot.header.size, permissions: slot.header.permissions,
                                  modifiedNs: slot.header.modifiedNs, createdNs: slot.header.createdNs,
                                  symlinkTarget: nil, xattrs: slot.header.xattrs),
                     toPath: slot.partPath)

        // Something may have appeared at the final name since planning; never overwrite it.
        let directory = (slot.partPath as NSString).deletingLastPathComponent
        let base = state.items[index].target.last ?? "file"
        let name = FileIO.availableName(in: URL(fileURLWithPath: directory), name: base) { candidate in
            (try? FileIO.stat((directory as NSString).appendingPathComponent(candidate))) != nil
        }.first!
        let finalPath = (directory as NSString).appendingPathComponent(name)
        guard rename(slot.partPath, finalPath) == 0 else {
            try? FileManager.default.removeItem(atPath: slot.partPath)
            throw mapError(errno)
        }
        state.items[index].target.removeLast()
        state.items[index].target.append(name)
        state.items[index].finished = true
        results[digest.id] = ItemResult(id: digest.id, outcome: .saved(path: state.items[index].target))
        reporter?.itemFinished()
        persist(force: true)
    }

    /// The sender couldn't read one of its own items; the rest of the transfer carries on.
    public func senderFailed(_ failure: ItemFailure) {
        guard let index = state.items.firstIndex(where: { $0.id == failure.id }) else { return }
        if let slot = current, slot.id == failure.id {
            _ = Darwin.close(slot.fd)
            current = nil
            try? FileManager.default.removeItem(atPath: slot.partPath)
        }
        state.items[index].done = 0
        results[failure.id] = ItemResult(id: failure.id, outcome: .failed(failure.message))
    }

    @discardableResult
    public func failItem(_ id: Int, reason: String) throws -> ItemResult {
        if let slot = current, slot.id == id {
            _ = Darwin.close(slot.fd)
            current = nil
            try? FileManager.default.removeItem(atPath: slot.partPath)
        }
        if let index = state.items.firstIndex(where: { $0.id == id }) { state.items[index].done = 0 }
        let result = ItemResult(id: id, outcome: .failed(reason))
        results[id] = result
        reporter?.itemFinished()
        persist(force: true)
        return result
    }

    /// Called after `finish`: completes folders and assembles the per-item results.
    public func finalize() -> Completion {
        // Folders get their permissions and dates once their contents are in place, deepest first.
        for folder in folderFinishing.sorted(by: { $0.path.count > $1.path.count }) {
            FileIO.setPermissions(folder.permissions, atPath: folder.path)
            FileIO.setModifiedTime(folder.modifiedNs, atPath: folder.path)
        }
        var ordered: [ItemResult] = []
        for item in state.items.sorted(by: { $0.id < $1.id }) {
            if let result = results[item.id] {
                ordered.append(result)
            } else if item.finished {
                ordered.append(ItemResult(id: item.id, outcome: .saved(path: item.target)))
            } else {
                ordered.append(ItemResult(id: item.id, outcome: .failed("wasn't received")))
            }
        }
        store.remove(state.transferID)
        store.tidyUp()
        reporter?.finish()
        return Completion(results: ordered)
    }

    /// The connection went away: keep what was received so a retry can continue.
    public func interrupt() {
        if let slot = current {
            _ = Darwin.close(slot.fd)
            current = nil
        }
        persist(force: true)
    }

    /// Nobody wants this one: remove the partial files and the record.
    public func abandon() {
        if let slot = current {
            _ = Darwin.close(slot.fd)
            current = nil
        }
        persist(force: true)
        store.abandon(state)
    }

    private func abandonOpen(reason: String) {
        guard let slot = current else { return }
        _ = Darwin.close(slot.fd)
        current = nil
        try? FileManager.default.removeItem(atPath: slot.partPath)
        if let index = state.items.firstIndex(where: { $0.id == slot.id }) {
            state.items[index].done = 0
            results[slot.id] = ItemResult(id: slot.id, outcome: .failed(reason))
        }
    }

    private func persist(force: Bool) {
        let now = uptime()
        guard force || now - lastSave >= 1 else { return }
        lastSave = now
        store.save(state)
    }

    private static func describe(_ error: Error) -> String {
        switch error {
        case let failure as TransferError: return failure.errorDescription ?? "couldn't be saved"
        case Fatal.diskFull: return "the disk filled up"
        case Fatal.cannotWrite(let name): return "couldn't be saved (\(name))"
        default: return (error as NSError).localizedDescription
        }
    }

    private func mapError(_ code: Int32) -> Error {
        switch code {
        case ENOSPC, EDQUOT: return Fatal.diskFull
        case EACCES, EPERM, EROFS: return TransferError.permissionDenied(String(cString: strerror(code)))
        default: return TransferError.writeFailed(String(cString: strerror(code)))
        }
    }
}
