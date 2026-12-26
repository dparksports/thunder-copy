import CryptoKit
import Foundation
import Network

/// Traffic keys for the two directions of an encrypted session.
public struct SessionKeys: Sendable {
    let sending: SymmetricKey
    let receiving: SymmetricKey
}

public enum RecordType {
    public static let message: UInt8 = 1
    public static let fileData: UInt8 = 2
}

/// One TCP connection. Until the handshake completes it carries small
/// plaintext frames; afterwards every frame is sealed with AES-GCM under a
/// per-direction counter. The receive side decrypts with the counter it
/// expects, never with anything taken from the wire, so reordered, replayed
/// or reflected frames fail to open.
public actor Connection {
    public enum Mode: Sendable {
        case encrypted(SessionKeys)
        case unencrypted
    }

    public enum Failure: Error, Equatable, Sendable {
        case closedByPeer
        case notConnected
        case notEncrypted
        case frameTooLarge(Int)
        case badRecord
    }

    /// Generous enough for manifests describing hundreds of thousands of items.
    public static let maxFrameLength = 128 * 1024 * 1024
    private static let plainFrameLimit = 1 << 20
    private static let tagLength = 16
    private static let readChunk = 4 * 1024 * 1024

    private let nw: NWConnection
    private let queue = DispatchQueue(label: "app.thundercopy.connection", qos: .userInitiated)
    private var buffer = Data()
    private var peerFinished = false
    private var failure: Error?
    private var mode: Mode?
    private var sendCounter: UInt64 = 0
    private var recvCounter: UInt64 = 0
    private var readyWaiters: [CheckedContinuation<Void, Error>] = []

    public init(_ nw: NWConnection) {
        self.nw = nw
        nw.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            Task { await self.handleState(state) }
        }
        nw.start(queue: queue)
    }

    private func handleState(_ state: NWConnection.State) {
        switch state {
        case .ready:
            let waiters = readyWaiters
            readyWaiters = []
            waiters.forEach { $0.resume() }
        case .failed(let error):
            fail(error)
        case .waiting(let error):
            // No route right now. Treat it as a failure rather than waiting indefinitely.
            fail(error)
        case .cancelled:
            fail(Failure.closedByPeer)
        case .setup, .preparing:
            break
        @unknown default:
            break
        }
    }

    private func fail(_ error: Error) {
        if failure == nil { failure = error }
        let waiters = readyWaiters
        readyWaiters = []
        waiters.forEach { $0.resume(throwing: error) }
    }

    public func waitUntilReady() async throws {
        if case .ready = nw.state { return }
        if let failure { throw failure }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            readyWaiters.append(continuation)
        }
    }

    public func close() {
        nw.cancel()
    }

    /// BSD name of the interface the connection is actually using.
    public func usedInterfaceName() -> String? {
        queue.sync { nw.currentPath?.availableInterfaces.first?.name }
    }

    /// Interface type of the active path (wiredEthernet, wifi, loopback, etc.).
    public func usedInterfaceType() -> NWInterface.InterfaceType? {
        queue.sync { nw.currentPath?.availableInterfaces.first?.type }
    }

    // MARK: Sending

    private func write(_ data: Data) async throws {
        if let failure { throw failure }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            nw.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    public func sendPlainFrame(_ payload: Data) async throws {
        var frame = Data(capacity: payload.count + 4)
        frame.appendBE(UInt32(payload.count))
        frame.append(payload)
        try await write(frame)
    }

    public func sendRecord(type: UInt8, payload: Data) async throws {
        switch mode {
        case nil:
            throw Failure.notEncrypted
        case .encrypted(let keys):
            let nonce = try AES.GCM.Nonce(data: Self.nonce(sendCounter))
            sendCounter &+= 1

            var plaintext = Data(capacity: payload.count + 1)
            plaintext.append(type)
            plaintext.append(payload)
            let sealed = try AES.GCM.seal(plaintext, using: keys.sending, nonce: nonce)

            var frame = Data(capacity: 4 + sealed.ciphertext.count + Self.tagLength)
            frame.appendBE(UInt32(sealed.ciphertext.count + Self.tagLength))
            frame.append(sealed.ciphertext)
            frame.append(sealed.tag)
            try await write(frame)
        case .unencrypted:
            var frame = Data(capacity: 5 + payload.count)
            frame.appendBE(UInt32(1 + payload.count))
            frame.append(type)
            frame.append(payload)
            try await write(frame)
        }
    }

    // MARK: Receiving

    private func readMore(maximum: Int) async throws -> Data {
        if let failure { throw failure }
        if peerFinished { throw Failure.closedByPeer }
        return try await withCheckedThrowingContinuation { continuation in
            nw.receive(minimumIncompleteLength: 1, maximumLength: maximum) { data, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, !data.isEmpty {
                    // The peer may close right after its last bytes; deliver those first.
                    continuation.resume(returning: data)
                } else if isComplete {
                    continuation.resume(throwing: Failure.closedByPeer)
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
    }

    private func readExact(_ count: Int) async throws -> Data {
        if buffer.count >= count {
            let head = Data(buffer.prefix(count))
            buffer.removeFirst(count)
            return head
        }
        if buffer.isEmpty { buffer.reserveCapacity(count) }
        while buffer.count < count {
            let remaining = count - buffer.count
            let piece = try await readMore(maximum: min(remaining, Self.readChunk))
            buffer.append(piece)
        }
        let head = Data(buffer.prefix(count))
        buffer.removeFirst(count)
        return head
    }

    public func receivePlainFrame() async throws -> Data {
        let header = try await readExact(4)
        let length = Int(header.readBE(UInt32.self, at: 0))
        guard length > 0, length <= Self.plainFrameLimit else { throw Failure.frameTooLarge(length) }
        return try await readExact(length)
    }

    public func activateEncryption(_ keys: SessionKeys) {
        self.mode = .encrypted(keys)
    }

    public func activatePlaintext() {
        self.mode = .unencrypted
    }

    public func receiveRecord() async throws -> (type: UInt8, payload: Data) {
        switch mode {
        case nil:
            throw Failure.notEncrypted
        case .encrypted(let keys):
            let header = try await readExact(4)
            let length = Int(header.readBE(UInt32.self, at: 0))
            guard length > Self.tagLength, length <= Self.maxFrameLength else { throw Failure.frameTooLarge(length) }
            let body = try await readExact(length)

            let box: AES.GCM.SealedBox
            do {
                box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: Self.nonce(recvCounter)),
                                            ciphertext: body.dropLast(Self.tagLength),
                                            tag: body.suffix(Self.tagLength))
            } catch {
                throw Failure.badRecord
            }
            let plaintext: Data
            do {
                plaintext = try AES.GCM.open(box, using: keys.receiving)
            } catch {
                throw Failure.badRecord
            }
            recvCounter &+= 1
            guard let type = plaintext.first else { throw Failure.badRecord }
            return (type, plaintext.dropFirst())
        case .unencrypted:
            let header = try await readExact(4)
            let length = Int(header.readBE(UInt32.self, at: 0))
            guard length >= 1, length <= Self.maxFrameLength else { throw Failure.frameTooLarge(length) }
            let body = try await readExact(length)
            guard let type = body.first else { throw Failure.badRecord }
            return (type, body.dropFirst())
        }
    }

    /// 4 zero bytes followed by the 8-byte counter.
    private static func nonce(_ counter: UInt64) -> Data {
        var data = Data(count: 4)
        data.appendBE(counter)
        return data
    }
}

extension Connection.Failure: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .closedByPeer: return "The connection to the other Mac was closed."
        case .notConnected: return "Not connected."
        case .notEncrypted: return "The connection isn't secured."
        case .frameTooLarge(let length): return "A message of unexpected size (\(length) bytes) arrived."
        case .badRecord: return "A message failed its integrity check."
        }
    }
}
