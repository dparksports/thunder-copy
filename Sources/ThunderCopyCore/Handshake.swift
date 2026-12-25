import CryptoKit
import Foundation

/// The other Mac as proven by the handshake: whoever finished it holds the
/// private key behind `publicKey`.
public struct PeerIdentity: Hashable, Sendable {
    public let fingerprint: String
    public var name: String
    public let publicKey: Data

    public init(fingerprint: String, name: String, publicKey: Data) {
        self.fingerprint = fingerprint
        self.name = name
        self.publicKey = publicKey
    }
}

public struct HandshakeResult: Sendable {
    public let peer: PeerIdentity
    /// True when the other Mac has already pinned this Mac's key.
    public let peerAlreadyTrustsUs: Bool
    /// Six digits for both screens when this Mac doesn't yet trust the peer; nil otherwise.
    public let pairingCode: String?
}

private struct Hello: Codable {
    let v: Int
    let name: String
    let key: Data
    let eph: Data
    let commit: Data
}

private struct Welcome: Codable {
    let v: Int
    let name: String
    let key: Data
    let eph: Data
    let commit: Data
    let trusts: Bool
}

private struct Reveal: Codable {
    let nonce: Data
    let signature: Data
}

/// Authenticated key exchange over one connection.
///
///   initiator -> responder: hello   (identity key, ephemeral key, SHA-256 of a secret nonce)
///   responder -> initiator: welcome (same, plus whether it already trusts the initiator)
///   initiator -> responder: reveal  (nonce, signature over everything so far including the nonce)
///   responder -> initiator: reveal  (nonce, signature over everything so far including both nonces)
///
/// Each side commits to its nonce before it can learn the other's, which is
/// what makes the pairing code unforgeable by a relay: a relay has to fix
/// both of its own nonces before either honest nonce is known, so the two
/// screens agree by chance only one time in a million.
public enum Handshake {
    public static let protocolVersion = 1

    public static func initiator(_ connection: Connection,
                                 identity: Identity,
                                 deviceName: String,
                                 expectedPeerKey: Data?,
                                 trustStore: TrustStore) async throws -> (HandshakeResult, SessionKeys) {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let eph = Curve25519.KeyAgreement.PrivateKey()
        let nonce = randomBytes(32)
        let commit = Data(SHA256.hash(data: nonce))
        let helloBytes = try encoder.encode(Hello(v: protocolVersion, name: deviceName, key: identity.publicKey,
                                                  eph: eph.publicKey.rawRepresentation, commit: commit))
        try await connection.sendPlainFrame(helloBytes)

        let welcomeBytes = try await connection.receivePlainFrame()
        let welcome: Welcome
        do { welcome = try decoder.decode(Welcome.self, from: welcomeBytes) }
        catch { throw TransferError.handshakeFailed("malformed reply") }
        guard welcome.v == protocolVersion else { throw TransferError.incompatibleVersion }
        guard welcome.key.count == 32, welcome.eph.count == 32, welcome.commit.count == 32 else {
            throw TransferError.handshakeFailed("malformed reply")
        }
        if let expectedPeerKey, expectedPeerKey != welcome.key { throw TransferError.identityMismatch }

        let signedByInitiator = transcript(helloBytes, welcomeBytes, nonce, nil)
        try await connection.sendPlainFrame(try encoder.encode(Reveal(nonce: nonce, signature: try identity.sign(signedByInitiator))))

        let answer: Reveal
        do { answer = try decoder.decode(Reveal.self, from: try await connection.receivePlainFrame()) }
        catch { throw TransferError.handshakeFailed("malformed reply") }
        guard answer.nonce.count == 32, Data(SHA256.hash(data: answer.nonce)) == welcome.commit else {
            throw TransferError.handshakeFailed("nonce commitment mismatch")
        }
        let salt = transcript(helloBytes, welcomeBytes, nonce, answer.nonce)
        guard Identity.verify(signature: answer.signature, for: salt, publicKey: welcome.key) else {
            throw TransferError.handshakeFailed("signature check failed")
        }

        let keys = try await derive(eph, peerEphemeral: welcome.eph, salt: salt, sending: true)
        await connection.activateEncryption(keys)
        let fingerprint = Identity.fingerprint(forPublicKey: welcome.key)
        let trusted = trustStore.isTrusted(fingerprint)
        let result = HandshakeResult(
            peer: PeerIdentity(fingerprint: fingerprint, name: Self.cleanName(welcome.name), publicKey: welcome.key),
            peerAlreadyTrustsUs: welcome.trusts,
            pairingCode: trusted ? nil : pairingCode(keyA: identity.publicKey, keyB: welcome.key,
                                                     nonceA: nonce, nonceB: answer.nonce))
        return (result, keys)
    }

    public static func responder(_ connection: Connection,
                                 identity: Identity,
                                 deviceName: String,
                                 trustStore: TrustStore) async throws -> (HandshakeResult, SessionKeys) {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let helloBytes = try await connection.receivePlainFrame()
        let hello: Hello
        do { hello = try decoder.decode(Hello.self, from: helloBytes) }
        catch { throw TransferError.handshakeFailed("malformed hello") }
        guard hello.v == protocolVersion else { throw TransferError.incompatibleVersion }
        guard hello.key.count == 32, hello.eph.count == 32, hello.commit.count == 32 else {
            throw TransferError.handshakeFailed("malformed hello")
        }

        let eph = Curve25519.KeyAgreement.PrivateKey()
        let nonce = randomBytes(32)
        let fingerprint = Identity.fingerprint(forPublicKey: hello.key)
        let trusted = trustStore.isTrusted(fingerprint)
        let welcomeBytes = try encoder.encode(Welcome(v: protocolVersion, name: deviceName, key: identity.publicKey,
                                                      eph: eph.publicKey.rawRepresentation,
                                                      commit: Data(SHA256.hash(data: nonce)), trusts: trusted))
        try await connection.sendPlainFrame(welcomeBytes)

        // Nothing about our nonce leaves until the caller has honoured its commitment.
        let reveal: Reveal
        do { reveal = try decoder.decode(Reveal.self, from: try await connection.receivePlainFrame()) }
        catch { throw TransferError.handshakeFailed("malformed reveal") }
        guard reveal.nonce.count == 32, Data(SHA256.hash(data: reveal.nonce)) == hello.commit else {
            throw TransferError.handshakeFailed("nonce commitment mismatch")
        }
        let signedByInitiator = transcript(helloBytes, welcomeBytes, reveal.nonce, nil)
        guard Identity.verify(signature: reveal.signature, for: signedByInitiator, publicKey: hello.key) else {
            throw TransferError.handshakeFailed("signature check failed")
        }

        let salt = transcript(helloBytes, welcomeBytes, reveal.nonce, nonce)
        try await connection.sendPlainFrame(try encoder.encode(Reveal(nonce: nonce, signature: try identity.sign(salt))))

        let keys = try await derive(eph, peerEphemeral: hello.eph, salt: salt, sending: false)
        await connection.activateEncryption(keys)
        let result = HandshakeResult(
            peer: PeerIdentity(fingerprint: fingerprint, name: Self.cleanName(hello.name), publicKey: hello.key),
            peerAlreadyTrustsUs: trusted,
            pairingCode: trusted ? nil : pairingCode(keyA: hello.key, keyB: identity.publicKey,
                                                     nonceA: reveal.nonce, nonceB: nonce))
        return (result, keys)
    }

    /// Six digits both Macs show on first contact, from both identity keys and both nonces.
    public static func pairingCode(keyA: Data, keyB: Data, nonceA: Data, nonceB: Data) -> String {
        var input = Data()
        input.append(keyA.lexicographicallyPrecedes(keyB) ? keyA : keyB)
        input.append(keyA.lexicographicallyPrecedes(keyB) ? keyB : keyA)
        input.append(nonceA.lexicographicallyPrecedes(nonceB) ? nonceA : nonceB)
        input.append(nonceA.lexicographicallyPrecedes(nonceB) ? nonceB : nonceA)
        let value = Data(SHA256.hash(data: input)).readBE(UInt32.self, at: 0) % 1_000_000
        return String(format: "%03d %03d", value / 1000, value % 1000)
    }

    private static func transcript(_ hello: Data, _ welcome: Data, _ initiatorNonce: Data, _ responderNonce: Data?) -> Data {
        var hasher = SHA256()
        hasher.update(data: hello)
        hasher.update(data: welcome)
        hasher.update(data: initiatorNonce)
        if let responderNonce { hasher.update(data: responderNonce) }
        return Data(hasher.finalize())
    }

    private static func derive(_ eph: Curve25519.KeyAgreement.PrivateKey,
                               peerEphemeral: Data,
                               salt: Data,
                               sending: Bool) async throws -> SessionKeys {
        let shared: SharedSecret
        do {
            shared = try eph.sharedSecretFromKeyAgreement(
                with: try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerEphemeral))
        } catch {
            throw TransferError.handshakeFailed("key exchange failed")
        }
        // An all-zero secret means the peer sent a degenerate key.
        guard !shared.withUnsafeBytes({ $0.allSatisfy { $0 == 0 } }) else {
            throw TransferError.handshakeFailed("key exchange failed")
        }
        let toResponder = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
                                                         sharedInfo: Data("ThunderCopy v1 initiator to responder".utf8),
                                                         outputByteCount: 32)
        let toInitiator = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
                                                         sharedInfo: Data("ThunderCopy v1 responder to initiator".utf8),
                                                         outputByteCount: 32)
        return sending ? SessionKeys(sending: toResponder, receiving: toInitiator)
                       : SessionKeys(sending: toInitiator, receiving: toResponder)
    }

    private static func cleanName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Mac" : String(trimmed.prefix(64))
    }
}
