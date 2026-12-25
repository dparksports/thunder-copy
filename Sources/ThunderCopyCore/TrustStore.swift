import Foundation

/// A Mac the user has accepted a transfer from (or to) at least once.
public struct TrustedPeer: Codable, Hashable, Sendable, Identifiable {
    public let fingerprint: String
    public var name: String
    public let publicKey: Data
    public var addedAt: Date

    public var id: String { fingerprint }

    public init(fingerprint: String, name: String, publicKey: Data, addedAt: Date = Date()) {
        self.fingerprint = fingerprint
        self.name = name
        self.publicKey = publicKey
        self.addedAt = addedAt
    }
}

/// Pinned peers, persisted as JSON.
public final class TrustStore: @unchecked Sendable {
    private var peers: [String: TrustedPeer] = [:]
    private let file: URL
    private let lock = NSLock()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(file: URL) {
        self.file = file
        if let data = try? Data(contentsOf: file),
           let stored = try? decoder.decode([String: TrustedPeer].self, from: data) {
            peers = stored
        }
    }

    public func peer(withFingerprint fingerprint: String) -> TrustedPeer? {
        lock.lock(); defer { lock.unlock() }
        return peers[fingerprint]
    }

    public func isTrusted(_ fingerprint: String) -> Bool {
        peer(withFingerprint: fingerprint) != nil
    }

    public func all() -> [TrustedPeer] {
        lock.lock(); defer { lock.unlock() }
        return peers.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Adds or updates. Returns true when the peer was not trusted before.
    @discardableResult
    public func trust(_ peer: TrustedPeer) -> Bool {
        lock.lock()
        let isNew = peers[peer.fingerprint] == nil
        peers[peer.fingerprint] = peer
        let snapshot = peers
        lock.unlock()
        persist(snapshot)
        return isNew
    }

    public func forget(fingerprint: String) {
        lock.lock()
        peers.removeValue(forKey: fingerprint)
        let snapshot = peers
        lock.unlock()
        persist(snapshot)
    }

    private func persist(_ snapshot: [String: TrustedPeer]) {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(snapshot).write(to: file, options: [.atomic])
        } catch {
            // A failed save costs nothing now; the next successful save catches up.
        }
    }
}
