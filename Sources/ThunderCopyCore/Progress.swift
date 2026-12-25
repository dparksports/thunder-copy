import Foundation

/// Counts bytes and items for one transfer and hands snapshots to the UI no
/// more often than ten times a second, so fast links don't flood the main thread.
public final class ProgressTracker: @unchecked Sendable {
    public struct Snapshot: Hashable, Sendable {
        public var bytesDone: UInt64
        public var bytesTotal: UInt64
        public var itemsDone: Int
        public var itemsTotal: Int
        public var currentPath: [String]
        public var fraction: Double { bytesTotal > 0 ? min(1, Double(bytesDone) / Double(bytesTotal)) : 1 }
    }

    public typealias Handler = @Sendable (Snapshot) -> Void

    private let lock = NSLock()
    private var snapshot = Snapshot(bytesDone: 0, bytesTotal: 0, itemsDone: 0, itemsTotal: 0, currentPath: [])
    private var lastEmission = -TimeInterval.greatestFiniteMagnitude
    private var handler: Handler?

    public init() {}

    public func observe(_ handler: @escaping Handler) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    public func configure(bytesTotal: UInt64, itemsTotal: Int, bytesAlreadyDone: UInt64 = 0, itemsAlreadyDone: Int = 0) {
        lock.lock()
        snapshot = Snapshot(bytesDone: bytesAlreadyDone, bytesTotal: bytesTotal, itemsDone: itemsAlreadyDone,
                            itemsTotal: itemsTotal, currentPath: [])
        lock.unlock()
        emit(force: true)
    }

    public func add(bytes: UInt64) {
        lock.lock()
        snapshot.bytesDone += bytes
        lock.unlock()
        emit(force: false)
    }

    public func itemFinished() {
        lock.lock()
        snapshot.itemsDone += 1
        lock.unlock()
        emit(force: false)
    }

    public func current(path: [String]) {
        lock.lock()
        snapshot.currentPath = path
        lock.unlock()
        emit(force: false)
    }

    public func finish() {
        lock.lock()
        snapshot.bytesDone = snapshot.bytesTotal
        snapshot.itemsDone = snapshot.itemsTotal
        snapshot.currentPath = []
        lock.unlock()
        emit(force: true)
    }

    public var latest: Snapshot {
        lock.lock(); defer { lock.unlock() }
        return snapshot
    }

    private func emit(force: Bool) {
        lock.lock()
        let now = uptime()
        guard force || now - lastEmission >= 0.1, let handler else { lock.unlock(); return }
        lastEmission = now
        let value = snapshot
        lock.unlock()
        handler(value)
    }
}
