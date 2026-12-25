import CryptoKit
import Foundation

/// This Mac's long-lived signing key. The hash of its public key is the
/// identity other Macs see and pin.
public struct Identity: Sendable {
    public let signingKey: Curve25519.Signing.PrivateKey

    public init(signingKey: Curve25519.Signing.PrivateKey) {
        self.signingKey = signingKey
    }

    public var publicKey: Data { signingKey.publicKey.rawRepresentation }

    /// First 16 hex characters of SHA-256 over the public key.
    public var fingerprint: String { String(hex(Data(SHA256.hash(data: publicKey))).prefix(16)) }

    public func sign(_ data: Data) throws -> Data { try signingKey.signature(for: data) }

    public static func fingerprint(forPublicKey key: Data) -> String {
        String(hex(Data(SHA256.hash(data: key))).prefix(16))
    }

    public static func verify(signature: Data, for data: Data, publicKey: Data) -> Bool {
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey) else { return false }
        return key.isValidSignature(signature, for: data)
    }

    /// Loads the key from `directory/identity.key`, creating it on first use.
    /// An existing-but-unreadable key is an error rather than being silently
    /// replaced, since replacing it would unpair every trusted Mac.
    public static func loadOrCreate(in directory: URL) throws -> Identity {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("identity.key").path

        if let data = fm.contents(atPath: path) {
            guard data.count == 32, let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data) else {
                throw TransferError.permissionDenied("the device identity at \(path) is unreadable")
            }
            return Identity(signingKey: key)
        }

        let key = Curve25519.Signing.PrivateKey()
        // Created with owner-only permissions from the start, so there is no
        // window in which the key is readable by other accounts.
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
        guard fd >= 0 else { throw TransferError.permissionDenied("couldn't create \(path)") }
        defer { close(fd) }
        let raw = key.rawRepresentation
        let written = raw.withUnsafeBytes { buffer in write(fd, buffer.baseAddress, raw.count) }
        guard written == raw.count else {
            close(fd)
            try? fm.removeItem(atPath: path)
            throw TransferError.writeFailed("couldn't save the device identity")
        }
        return Identity(signingKey: key)
    }
}
