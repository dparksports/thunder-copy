import Foundation
import Security

/// Errors that can be shown to a person as a sentence.
public enum TransferError: Error, LocalizedError, Sendable, Equatable {
    case timedOut(String)
    case connectionFailed(String)
    case peerDeclined(DeclineReason)
    case cancelledByPeer(CancelReason)
    case incompatibleVersion
    case handshakeFailed(String)
    case identityMismatch
    case busy
    case protocolError(String)
    case fileChanged(String)
    case nothingSelected
    case unreadable(String)
    case writeFailed(String)
    case diskFull
    case permissionDenied(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .timedOut(let what): return "Timed out while waiting for \(what)."
        case .connectionFailed(let detail): return "Couldn't connect (\(detail))."
        case .peerDeclined(let reason): return reason.userMessage
        case .cancelledByPeer(let reason): return reason.userMessage
        case .incompatibleVersion: return "The other Mac is running a different version of ThunderCopy."
        case .handshakeFailed(let detail): return "Couldn't establish a secure connection (\(detail))."
        case .identityMismatch: return "The other Mac's identity didn't match the one you trusted."
        case .busy: return "A transfer is already in progress."
        case .protocolError(let detail): return "The other Mac sent something unexpected (\(detail))."
        case .fileChanged(let name): return "\(name) changed while it was being sent."
        case .nothingSelected: return "Nothing was selected to send."
        case .unreadable(let name): return "\(name) couldn't be read."
        case .writeFailed(let detail): return "Writing a file failed (\(detail))."
        case .diskFull: return "There isn't enough free space to finish."
        case .permissionDenied(let detail): return "Permission was denied (\(detail))."
        case .cancelled: return "The transfer was cancelled."
        }
    }
}

public struct TimeoutError: Error, Sendable {}

/// Runs `body` with a deadline. On expiry `onTimeout` runs first (typically
/// closing the connection so a suspended read inside `body` wakes up), then
/// the call throws.
public func withTimeout<T: Sendable>(_ seconds: TimeInterval,
                                     onTimeout: @escaping @Sendable () async -> Void = {},
                                     _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            await onTimeout()
            throw TimeoutError()
        }
        guard let first = try await group.next() else { throw TimeoutError() }
        group.cancelAll()
        return first
    }
}

public func hex(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}

public func randomBytes(_ count: Int) -> Data {
    var data = Data(count: count)
    if count == 0 { return data }
    let status = data.withUnsafeMutableBytes { raw -> Int32 in
        guard let base = raw.baseAddress else { return errSecParam }
        return SecRandomCopyBytes(kSecRandomDefault, count, base)
    }
    precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
    return data
}

/// Monotonic seconds, for measuring durations and speeds.
public func uptime() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

extension Data {
    /// Appends a big-endian unsigned integer.
    public mutating func appendBE<T: FixedWidthInteger>(_ value: T) {
        var be = value.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }

    /// Reads a big-endian unsigned integer `offset` bytes from the start of the data.
    /// Offsets are relative to the start, so it is safe on slices (`dropFirst` and friends),
    /// whose first index isn't zero.
    public func readBE<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
        var value: T = 0
        let start = startIndex + offset
        for byte in self[start..<(start + MemoryLayout<T>.size)] {
            value = (value << 8) | T(byte)
        }
        return value
    }
}
