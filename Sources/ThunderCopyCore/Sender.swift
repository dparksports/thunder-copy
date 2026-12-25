import CryptoKit
import Darwin
import Foundation

/// Streams one manifest over an accepted connection. Items go out strictly in
/// manifest order on the single connection; nothing is written at the far end
/// under its final name until the receiver has verified it.
public final class Sender {
    public static let chunkSize = 4 * 1024 * 1024

    /// Control messages arriving while data flows the other way.
    private final class Inbox: @unchecked Sendable {
        enum Disposition { case more, finished }

        private let lock = NSLock()
        private var completion: Completion?
        private var cancelNotice: CancelNotice?
        private var failure: Error?

        func record(_ message: Message) -> Disposition {
            lock.lock(); defer { lock.unlock() }
            switch message {
            case .complete(let value): completion = value; return .finished
            case .cancel(let notice): cancelNotice = notice; return .finished
            default: return .more
            }
        }

        func fail(_ error: Error) {
            lock.lock(); defer { lock.unlock() }
            if failure == nil { failure = error }
        }

        var completionValue: Completion? { lock.lock(); defer { lock.unlock() }; return completion }
        var cancel: CancelNotice? { lock.lock(); defer { lock.unlock() }; return cancelNotice }
        var failureValue: Error? { lock.lock(); defer { lock.unlock() }; return failure }
    }

    private let manifest: TransferManifest
    private let connection: Connection
    private let acceptance: Acceptance
    private let reporter: ProgressTracker

    public init(manifest: TransferManifest, connection: Connection, acceptance: Acceptance, reporter: ProgressTracker) {
        self.manifest = manifest
        self.connection = connection
        self.acceptance = acceptance
        self.reporter = reporter
    }

    /// Per-item results from the receiving Mac. Throws only when the transfer as a whole failed.
    public func run() async throws -> Completion {
        let inbox = Inbox()
        let reader = Task { [connection] () -> Completion? in
            while true {
                do {
                    let record = try await connection.receiveRecord()
                    guard record.type == RecordType.message else { continue }
                    if case .finished = inbox.record(try Message.decode(record.payload)) { return inbox.completionValue }
                } catch {
                    inbox.fail(error)
                    return nil
                }
            }
        }
        defer { reader.cancel() }

        var offsets: [Int: UInt64] = [:]
        for entry in acceptance.offsets { offsets[entry.id] = entry.done }
        let completed = Set(acceptance.completed)
        reporter.configure(bytesTotal: manifest.info.bytes, itemsTotal: manifest.items.count,
                           bytesAlreadyDone: offsets.values.reduce(0, +), itemsAlreadyDone: completed.count)

        do {
            try await connection.sendRecord(type: RecordType.message, payload: try Message.begin.encoded())
            for item in manifest.items {
                try Task.checkCancellation()
                if let notice = inbox.cancel { throw TransferError.cancelledByPeer(notice.reason) }
                if completed.contains(item.id) { continue }
                guard let source = manifest.sources[item.id] else { continue }
                _ = try await sendItem(item, from: source, offset: offsets[item.id] ?? 0, inbox: inbox)
            }
            try await connection.sendRecord(type: RecordType.message, payload: try Message.finish.encoded())
        } catch {
            if let notice = inbox.cancel { throw TransferError.cancelledByPeer(notice.reason) }
            throw error
        }

        // The receiver verifies, renames and reports back.
        let completion = try await withTimeout(180, onTimeout: { [connection] in await connection.close() }) { await reader.value }
        if let notice = inbox.cancel { throw TransferError.cancelledByPeer(notice.reason) }
        guard let completion else {
            throw inbox.failureValue ?? TransferError.connectionFailed("the connection closed before the other Mac confirmed the files")
        }
        reporter.finish()
        return completion
    }

    /// Sends one item. Returns nil on success, or a short reason the receiver is told about.
    private func sendItem(_ item: ManifestItem, from source: URL, offset: UInt64, inbox: Inbox) async throws -> String? {
        func announceFailure(_ reason: String) async throws -> String {
            try? await connection.sendRecord(type: RecordType.message,
                                             payload: try Message.itemFailed(ItemFailure(id: item.id, message: reason)).encoded())
            reporter.itemFinished()
            return reason
        }

        let path = source.path
        guard let metadata = FileIO.readMetadata(atPath: path), metadata.kind == item.kind,
              item.kind != .file || metadata.size == item.size else {
            return try await announceFailure("couldn't be read on the sending Mac")
        }
        let header = ItemHeader(id: item.id, kind: metadata.kind, size: item.size, permissions: metadata.permissions,
                                modifiedNs: metadata.modifiedNs, createdNs: metadata.createdNs,
                                symlinkTarget: metadata.symlinkTarget, xattrs: metadata.xattrs)
        try await connection.sendRecord(type: RecordType.message, payload: try Message.itemStart(header).encoded())
        guard item.kind == .file else {
            reporter.itemFinished()
            return nil
        }

        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return try await announceFailure("couldn't be opened on the sending Mac") }
        defer { _ = Darwin.close(fd) }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: Self.chunkSize)
        var position: UInt64 = 0

        // Read the part the receiver already has so the digest covers the whole file,
        // not just the bytes sent this time.
        while position < offset {
            let n = pread(fd, &buffer, Int(min(UInt64(Self.chunkSize), offset - position)), off_t(position))
            guard n > 0 else { return try await announceFailure("changed since the earlier attempt") }
            hasher.update(data: Data(buffer[0..<n]))
            position += UInt64(n)
        }

        while position < item.size {
            try Task.checkCancellation()
            if let notice = inbox.cancel { throw TransferError.cancelledByPeer(notice.reason) }
            let n = pread(fd, &buffer, Int(min(UInt64(Self.chunkSize), item.size - position)), off_t(position))
            guard n > 0 else { break }
            let chunk = Data(buffer[0..<n])
            hasher.update(data: chunk)

            var payload = Data(capacity: 12 + n)
            payload.appendBE(UInt32(item.id))
            payload.appendBE(position)
            payload.append(chunk)
            try await connection.sendRecord(type: RecordType.fileData, payload: payload)
            position += UInt64(n)
            reporter.add(bytes: UInt64(n))
        }

        // The file has to end exactly where the manifest said it did.
        var probe: UInt8 = 0
        guard position == item.size, pread(fd, &probe, 1, off_t(item.size)) == 0 else {
            return try await announceFailure("changed while it was being sent")
        }
        try await connection.sendRecord(type: RecordType.message,
                                        payload: try Message.itemEnd(ItemDigest(id: item.id, sha256: Data(hasher.finalize()))).encoded())
        reporter.itemFinished()
        return nil
    }
}
