import CryptoKit
import Network
import Testing
import Foundation
@testable import ThunderCopyCore

/// A connected pair of raw connections over loopback.
enum Loopback {
    final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: T?
        var value: T? {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
    }

    static func pair() async throws -> (Connection, Connection) {
        let port = try #require(NWEndpoint.Port(rawValue: TestSupport.freePort()))
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        let listener = try NWListener(using: parameters)
        let accepted = Box<Connection>()
        listener.newConnectionHandler = { accepted.value = Connection($0) }
        listener.start(queue: DispatchQueue(label: "test.listener"))
        defer { listener.cancel() }

        let client = Connection(NWConnection(to: .hostPort(host: "127.0.0.1", port: port), using: .tcp))
        try await withTimeout(10, onTimeout: { [client] in await client.close() }) { try await client.waitUntilReady() }
        let deadline = uptime() + 5
        while accepted.value == nil && uptime() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        return (client, try #require(accepted.value))
    }

    /// The body of one record (ciphertext and tag) sealed with `key` under `counter`.
    /// Send it with `sendPlainFrame`, which adds the length prefix a record needs.
    static func wireFrame(_ plaintext: Data, key: SymmetricKey, counter: UInt64) throws -> Data {
        var nonce = Data(count: 4)
        nonce.appendBE(counter)
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: try AES.GCM.Nonce(data: nonce))
        return sealed.ciphertext + sealed.tag
    }
}

/// The record layer and the handshake, exercised directly. Each test here stands
/// for a way an encrypted transport can look right and be wrong.
@Suite(.serialized) struct RecordLayerTests {
    private let clientKey = SymmetricKey(size: .bits256)
    private let serverKey = SymmetricKey(size: .bits256)

    private func sealedPair() async throws -> (Connection, Connection) {
        let (client, server) = try await Loopback.pair()
        await client.activateEncryption(SessionKeys(sending: clientKey, receiving: serverKey))
        await server.activateEncryption(SessionKeys(sending: serverKey, receiving: clientKey))
        return (client, server)
    }

    private func failure(_ body: () async throws -> Void) async -> Connection.Failure? {
        do { try await body() } catch let error as Connection.Failure { return error } catch { return nil }
        return nil
    }

    @Test func sealedRecordsOpenBothWays() async throws {
        let (client, server) = try await sealedPair()
        let payload = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        try await client.sendRecord(type: RecordType.fileData, payload: payload)
        try await server.sendRecord(type: RecordType.message, payload: Data("ok".utf8))

        let atServer = try await server.receiveRecord()
        let atClient = try await client.receiveRecord()
        #expect(atServer.type == RecordType.fileData && atServer.payload == payload)
        #expect(atClient.type == RecordType.message && atClient.payload == Data("ok".utf8))
    }

    @Test func aByteChangedInTransitFailsToOpen() async throws {
        let (client, server) = try await sealedPair()
        var frame = try Loopback.wireFrame(Data([RecordType.message]) + Data("hello".utf8), key: clientKey, counter: 0)
        frame[frame.count - 5] ^= 0x01
        try await client.sendPlainFrame(frame)
        #expect(await failure { _ = try await server.receiveRecord() } == .badRecord)
    }

    @Test func aReplayedRecordFailsToOpen() async throws {
        let (client, server) = try await sealedPair()
        let plaintext = Data([RecordType.message]) + Data("first".utf8)
        try await client.sendPlainFrame(try Loopback.wireFrame(plaintext, key: clientKey, counter: 0))
        let first = try await server.receiveRecord()
        #expect(first.payload == Data("first".utf8))
        // The same record again: valid on its own, but the counter has moved on.
        try await client.sendPlainFrame(try Loopback.wireFrame(plaintext, key: clientKey, counter: 0))
        #expect(await failure { _ = try await server.receiveRecord() } == .badRecord)
    }

    @Test func aReflectedRecordFailsToOpen() async throws {
        let (client, server) = try await sealedPair()
        // The server's own direction, sent back at it by the client.
        let reflected = try Loopback.wireFrame(Data([RecordType.message]) + Data("from server".utf8), key: serverKey, counter: 0)
        try await client.sendPlainFrame(reflected)
        #expect(await failure { _ = try await server.receiveRecord() } == .badRecord)
    }

    @Test func aSkippedCounterFailsToOpen() async throws {
        let (client, server) = try await sealedPair()
        try await client.sendPlainFrame(try Loopback.wireFrame(Data([RecordType.message]), key: clientKey, counter: 1))
        #expect(await failure { _ = try await server.receiveRecord() } == .badRecord)
    }

    @Test func realHandshakeAgreesOnCodeKeysAndNames() async throws {
        let (client, server) = try await Loopback.pair()
        let alice = Identity(signingKey: Curve25519.Signing.PrivateKey())
        let bob = Identity(signingKey: Curve25519.Signing.PrivateKey())
        let root = try TestSupport.temporaryDirectory("handshake")
        defer { try? FileManager.default.removeItem(at: root) }
        let aliceTrust = TrustStore(file: root.appendingPathComponent("alice.json"))
        let bobTrust = TrustStore(file: root.appendingPathComponent("bob.json"))

        async let fromClient = Handshake.initiator(client, identity: alice, deviceName: "Alice's MacBook Pro",
                                                   expectedPeerKey: nil, trustStore: aliceTrust)
        async let fromServer = Handshake.responder(server, identity: bob, deviceName: "Bob's Mac mini", trustStore: bobTrust)
        let (forAlice, _) = try await fromClient
        let (forBob, _) = try await fromServer

        #expect(forAlice.peer.fingerprint == bob.fingerprint)
        #expect(forAlice.peer.name == "Bob's Mac mini")
        #expect(forBob.peer.fingerprint == alice.fingerprint)
        #expect(forBob.peer.name == "Alice's MacBook Pro")
        let code = try #require(forAlice.pairingCode)
        #expect(code == forBob.pairingCode, "both screens must show the same code")
        #expect(code.range(of: #"^\d{3} \d{3}$"#, options: .regularExpression) != nil)
        #expect(!forAlice.peerAlreadyTrustsUs && !forBob.peerAlreadyTrustsUs)

        // Encryption is live in both directions straight after.
        try await client.sendRecord(type: RecordType.message, payload: Data("hi Bob".utf8))
        try await server.sendRecord(type: RecordType.message, payload: Data("hi Alice".utf8))
        let atServer = try await server.receiveRecord()
        let atClient = try await client.receiveRecord()
        #expect(atServer.payload == Data("hi Bob".utf8))
        #expect(atClient.payload == Data("hi Alice".utf8))
    }

    @Test func trustedPeersSkipTheCode() async throws {
        let (client, server) = try await Loopback.pair()
        let alice = Identity(signingKey: Curve25519.Signing.PrivateKey())
        let bob = Identity(signingKey: Curve25519.Signing.PrivateKey())
        let root = try TestSupport.temporaryDirectory("handshake-trust")
        defer { try? FileManager.default.removeItem(at: root) }
        let aliceTrust = TrustStore(file: root.appendingPathComponent("alice.json"))
        let bobTrust = TrustStore(file: root.appendingPathComponent("bob.json"))
        aliceTrust.trust(TrustedPeer(fingerprint: bob.fingerprint, name: "Bob", publicKey: bob.publicKey))
        bobTrust.trust(TrustedPeer(fingerprint: alice.fingerprint, name: "Alice", publicKey: alice.publicKey))

        async let fromClient = Handshake.initiator(client, identity: alice, deviceName: "Alice", expectedPeerKey: bob.publicKey, trustStore: aliceTrust)
        async let fromServer = Handshake.responder(server, identity: bob, deviceName: "Bob", trustStore: bobTrust)
        let (forAlice, _) = try await fromClient
        let (forBob, _) = try await fromServer
        #expect(forAlice.pairingCode == nil && forBob.pairingCode == nil)
        #expect(forAlice.peerAlreadyTrustsUs && forBob.peerAlreadyTrustsUs)
    }

    @Test func codesDifferBetweenSessions() {
        let keyA = randomBytes(32), keyB = randomBytes(32), nonceA = randomBytes(32), nonceB = randomBytes(32)
        let first = Handshake.pairingCode(keyA: keyA, keyB: keyB, nonceA: nonceA, nonceB: nonceB)
        #expect(first == Handshake.pairingCode(keyA: keyB, keyB: keyA, nonceA: nonceB, nonceB: nonceA), "order must not matter")
        #expect(first != Handshake.pairingCode(keyA: keyA, keyB: keyB, nonceA: nonceA, nonceB: randomBytes(32)))
    }
}

@Suite struct ManifestTests {
    private func make(_ body: (URL) throws -> Void) throws -> URL {
        let root = try TestSupport.temporaryDirectory("manifest")
        try body(root)
        return root
    }

    @Test func foldersListParentsFirstAndSiblingsSorted() throws {
        let root = try make { root in
            try FileManager.default.createDirectory(at: root.appendingPathComponent("zeta/inner/b"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: root.appendingPathComponent("zeta/inner/a"), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: root.appendingPathComponent("zeta/inner/b/second.txt"))
            try Data("x".utf8).write(to: root.appendingPathComponent("zeta/inner/a/first.txt"))
            try Data("x".utf8).write(to: root.appendingPathComponent("zeta/top.txt"))
        }
        let manifest = try ManifestBuilder.build([root.appendingPathComponent("zeta")])
        #expect(manifest.items.map { $0.path.joined(separator: "/") } == [
            "zeta", "zeta/inner", "zeta/inner/a", "zeta/inner/a/first.txt", "zeta/inner/b", "zeta/inner/b/second.txt", "zeta/top.txt",
        ])
        #expect(manifest.items.map(\.id) == Array(0..<7))
        #expect(manifest.info == TransferInfo(files: 3, folders: 4, links: 0, bytes: 3))
        for item in manifest.items { #expect(manifest.sources[item.id] != nil) }
    }

    @Test func hiddenFilesAreIncludedAndLinksAreNotFollowed() throws {
        let root = try make { root in
            try FileManager.default.createDirectory(at: root.appendingPathComponent("real"), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: root.appendingPathComponent("real/inside.txt"))
            try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("real/link"), withDestinationURL: root.appendingPathComponent("real"))
            try Data("x".utf8).write(to: root.appendingPathComponent("real/.hidden"))
        }
        let manifest = try ManifestBuilder.build([root.appendingPathComponent("real")])
        #expect(manifest.items.map { $0.path.joined(separator: "/") } == ["real", "real/.hidden", "real/inside.txt", "real/link"])
        #expect(manifest.items.last?.kind == .symbolicLink)
        #expect(manifest.info.links == 1 && manifest.info.files == 2)
    }

    @Test func sameNamesFromDifferentFoldersAreToldApart() throws {
        let root = try make { root in
            try FileManager.default.createDirectory(at: root.appendingPathComponent("one"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: root.appendingPathComponent("two"), withIntermediateDirectories: true)
            try Data("1".utf8).write(to: root.appendingPathComponent("one/report.final.pdf"))
            try Data("2".utf8).write(to: root.appendingPathComponent("two/report.final.pdf"))
        }
        let manifest = try ManifestBuilder.build([root.appendingPathComponent("one/report.final.pdf"), root.appendingPathComponent("two/report.final.pdf")])
        // Both survive under distinct names; the list itself is sorted by path.
        #expect(Set(manifest.items.map { $0.path.joined(separator: "/") }) == ["report.final.pdf", "report.final 2.pdf"])
    }

    @Test func digestIdentifiesContentNotTheAttempt() throws {
        let root = try make { root in try Data("same".utf8).write(to: root.appendingPathComponent("a.txt")) }
        let file = root.appendingPathComponent("a.txt")
        let first = try ManifestBuilder.build([file])
        let second = try ManifestBuilder.build([file])
        #expect(first.transferID != second.transferID)
        #expect(first.digest == second.digest, "a retry of the same files must be recognisable")

        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: file.path)
        #expect(try ManifestBuilder.build([file]).digest != first.digest)
    }

    @Test func emptySelectionIsAnErrorNotACrash() throws {
        #expect(throws: TransferError.nothingSelected) { _ = try ManifestBuilder.build([]) }
        #expect(throws: TransferError.unreadable("missing.txt")) { _ = try ManifestBuilder.build([URL(fileURLWithPath: "/nonexistent/missing.txt")]) }
    }
}

@Suite struct FileIOTests {
    @Test func keepBothNamesReadLikeFinder() {
        #expect(FileIO.keepBothName(base: "report.pdf", number: 2) == "report 2.pdf")
        #expect(FileIO.keepBothName(base: "archive.tar.gz", number: 3) == "archive.tar 3.gz")
        #expect(FileIO.keepBothName(base: ".bashrc", number: 2) == ".bashrc 2")
        #expect(FileIO.keepBothName(base: "noext", number: 2) == "noext 2")
        #expect(FileIO.keepBothName(base: "trailing.", number: 2) == "trailing. 2")
    }

    @Test func onlyPlainComponentsPass() {
        for bad in ["", ".", "..", "a/b", "a\u{0}b", "..."] { #expect(!FileIO.isSafeComponent(bad), "\(bad.debugDescription) must be refused") }
        for good in ["normal", "with space", "héllo", "a.b", ".hidden", "a\\b"] { #expect(FileIO.isSafeComponent(good), "\(good) must be allowed") }
    }

    @Test func attributesRoundTrip() throws {
        let root = try TestSupport.temporaryDirectory("fileio")
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("notes.txt").path
        try Data("body".utf8).write(to: URL(fileURLWithPath: path))
        let metadata = FileMetadata(kind: .file, size: 4, permissions: 0o640, modifiedNs: 1_650_000_000_123_456_789,
                                    createdNs: 1_600_000_000_000_000_000,
                                    symlinkTarget: nil,
                                    xattrs: [XattrRecord(name: "com.apple.metadata:_kMDItemUserTags", value: Data("Red\nGreen\n".utf8)),
                                             XattrRecord(name: "custom.empty", value: Data())])
        FileIO.apply(metadata, toPath: path)

        let read = try #require(FileIO.readMetadata(atPath: path))
        #expect(read.kind == .file && read.size == 4)
        #expect(read.permissions == 0o640)
        #expect(read.modifiedNs == metadata.modifiedNs)
        #expect(abs((read.createdNs ?? 0) - metadata.createdNs!) < 2_000_000_000, "creation date should carry over to within two seconds")
        #expect(read.xattrs.contains(XattrRecord(name: "com.apple.metadata:_kMDItemUserTags", value: Data("Red\nGreen\n".utf8))))
        #expect(read.xattrs.contains { $0.name == "custom.empty" && $0.value.isEmpty })
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("body".utf8))
    }

    @Test func availableNameSkipsOccupiedNames() throws {
        let root = try TestSupport.temporaryDirectory("names")
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("a".utf8).write(to: root.appendingPathComponent("x.txt"))
        try Data("b".utf8).write(to: root.appendingPathComponent("x 2.txt"))
        let taken = { (name: String) in (try? FileIO.stat(root.appendingPathComponent(name).path)) != nil }
        #expect(FileIO.availableName(in: root, name: "x.txt", isTaken: taken).first == "x 3.txt")
        #expect(FileIO.availableName(in: root, name: "free.txt", isTaken: taken).first == "free.txt")
    }

    @Test func linkTargetIsReadNotFollowed() throws {
        let root = try TestSupport.temporaryDirectory("links")
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("x".utf8).write(to: root.appendingPathComponent("target.txt"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: root.appendingPathComponent("target.txt"))
        let metadata = try #require(FileIO.readMetadata(atPath: root.appendingPathComponent("link").path))
        #expect(metadata.kind == .symbolicLink)
        #expect(metadata.symlinkTarget == root.appendingPathComponent("target.txt").path)
    }
}

/// The receiving side on its own: what must never happen to files on this Mac.
@Suite struct ReceiveSessionTests {
    private let alice = Identity(signingKey: Curve25519.Signing.PrivateKey())
    private var peer: PeerIdentity {
        PeerIdentity(fingerprint: alice.fingerprint, name: "Alice", publicKey: alice.publicKey)
    }

    private func offer(_ items: [(String, UInt64)]) throws -> (URL, Offer) {
        let destination = try TestSupport.temporaryDirectory("receive")
        let manifest = items.enumerated().map { ManifestItem(id: $0.offset, path: $0.element.0.split(separator: "/").map(String.init), kind: .file, size: $0.element.1, modifiedNs: 0) }
        let info = TransferInfo(files: items.count, bytes: items.reduce(0) { $0 + $1.1 })
        return (destination, Offer(protocolVersion: Handshake.protocolVersion, transferID: UUID().uuidString, items: manifest, info: info,
                                   manifestDigest: ManifestBuilder.digest(of: manifest)))
    }

    private func header(_ id: Int, size: UInt64) -> ItemHeader {
        ItemHeader(id: id, kind: .file, size: size, permissions: 0o644, modifiedNs: 0, createdNs: nil, symlinkTarget: nil, xattrs: [])
    }

    @Test func aFileThatDoesntMatchItsDigestNeverTakesItsName() throws {
        let (destination, offer) = try offer([("important.txt", 5)])
        let session = try ReceiveSession.accept(offer, from: peer, destination: destination)
        try session.beginItem(header(0, size: 5))
        try session.write(item: 0, offset: 0, bytes: Data("other".utf8))
        try session.finishItem(ItemDigest(id: 0, sha256: TestSupport.sha256("right")))

        #expect(TestSupport.everything(under: destination).filter { !$0.hasPrefix(".thundercopy") }.isEmpty)
        if case .failed = session.resultsSoFar.first?.outcome {} else { Issue.record("the item should be reported as failed") }
        #expect(!session.state.items[0].finished)
    }

    @Test func dataBeforeStartOrOutOfOrderIsRefused() throws {
        let (destination, offer) = try offer([("a.txt", 10)])
        let session = try ReceiveSession.accept(offer, from: peer, destination: destination)
        #expect(throws: TransferError.self) { try session.write(item: 0, offset: 0, bytes: Data(repeating: 1, count: 4)) }
        try session.beginItem(header(0, size: 10))
        try session.write(item: 0, offset: 0, bytes: Data(repeating: 1, count: 4))
        #expect(throws: TransferError.self) { try session.write(item: 0, offset: 9, bytes: Data(repeating: 1, count: 1)) }
        #expect(throws: TransferError.self) { try session.write(item: 0, offset: 4, bytes: Data(repeating: 1, count: 7)) }
    }

    @Test func pathsLeadingOutsideTheDestinationAreRefused() throws {
        let (destination, offer) = try offer([("../escape.txt", 1)])
        #expect(throws: TransferError.self) { _ = try ReceiveSession.accept(offer, from: peer, destination: destination) }
        #expect(throws: TransferError.self) { try ReceiveSession.validate(offer) }
    }

    @Test func aNameTakenAfterPlanningIsStillNotOverwritten() throws {
        let (destination, offer) = try offer([("x.txt", 2)])
        let session = try ReceiveSession.accept(offer, from: peer, destination: destination)
        try session.beginItem(header(0, size: 2))
        try session.write(item: 0, offset: 0, bytes: Data("ok".utf8))
        // Someone saves a file of the same name while the transfer is running.
        try Data("theirs".utf8).write(to: destination.appendingPathComponent("x.txt"))
        try session.finishItem(ItemDigest(id: 0, sha256: TestSupport.sha256("ok")))

        #expect(try Data(contentsOf: destination.appendingPathComponent("x.txt")) == Data("theirs".utf8))
        #expect(try Data(contentsOf: destination.appendingPathComponent("x 2.txt")) == Data("ok".utf8))
        #expect(session.state.items[0].target == ["x 2.txt"])
    }

    @Test func aFileThatStopsEarlyIsNotKept() throws {
        let (destination, offer) = try offer([("short.txt", 100)])
        let session = try ReceiveSession.accept(offer, from: peer, destination: destination)
        try session.beginItem(header(0, size: 100))
        try session.write(item: 0, offset: 0, bytes: Data(repeating: 1, count: 40))
        try session.finishItem(ItemDigest(id: 0, sha256: TestSupport.sha256("whatever")))
        #expect(TestSupport.everything(under: destination).filter { $0.contains("short") }.isEmpty)
    }

    @Test func decliningRemovesPartialFiles() throws {
        let (destination, offer) = try offer([("gone.bin", 1000)])
        let session = try ReceiveSession.accept(offer, from: peer, destination: destination)
        try session.beginItem(header(0, size: 1000))
        try session.write(item: 0, offset: 0, bytes: Data(repeating: 1, count: 500))
        session.abandon()
        #expect(TestSupport.everything(under: destination).filter { $0.contains("gone") }.isEmpty)
        #expect(ReceiveStateStore(destination: destination).all().isEmpty)
    }
}

@Suite struct LinkMonitorTests {
    @Test func thunderboltPortsAreFoundThroughIOKit() {
        let ports = LinkMonitor.thunderboltPortInterfaces()
        // This Mac may have no Thunderbolt at all; if it has, the ports must be plain interface names.
        for port in ports { #expect(port.range(of: #"^en\d+$"#, options: .regularExpression) != nil, "unexpected port \(port)") }
    }

    @Test func bridgeMembershipIsReadFromIfconfigOutput() {
        let sample = """
        bridge0: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500
                options=63<RXCSUM,TXCSUM,TSO4,TSO6>
                Configuration:
                        id 0:0:0:0:0:0 priority 0 hellotime 0 fwddelay 0
                member: en1 flags=3<LEARNING,DISCOVER>
                        ifmaxaddr 0 port 10 priority 0 path cost 0
                member: en6 flags=3<LEARNING,DISCOVER>
                        ifmaxaddr 0 port 11 priority 0 path cost 0
                member: en2 flags=3<LEARNING,DISCOVER>
        """
        #expect(LinkMonitor.members(ofBridge: sample) == ["en1", "en6", "en2"])
        #expect(LinkMonitor.members(ofBridge: "bridge100: flags=8863\n").isEmpty)
    }

    @Test func refreshProducesAConsistentPicture() {
        let monitor = LinkMonitor()
        monitor.refresh()
        let snapshot = monitor.snapshot
        #expect(snapshot.hasThunderbolt == !(snapshot.thunderboltPorts.isEmpty && snapshot.thunderboltBridges.isEmpty))
        #expect(!snapshot.thunderboltInterfaces.contains("en0") || snapshot.thunderboltPorts.contains("en0"))
        // Whatever grouping ifconfig reports, the snapshot knows about it.
        let ports = snapshot.thunderboltPorts
        let bridges = LinkMonitor.bridges(containingAnyOf: ports)
        for bridge in bridges { #expect(snapshot.thunderboltBridges.contains(bridge)) }
        if !ports.isEmpty && !bridges.isEmpty { #expect(snapshot.hasThunderbolt) }
    }
}

@Suite struct SmallPartsTests {
    @Test func txtRecordsRoundTrip() {
        let fields = ["id": "0123456789abcdef", "v": "1", "name": "Alice's MacBook Pro"]
        let data = Discovery.txtData(fields)
        #expect(Discovery.parseTXT(data) == fields)
        #expect(Discovery.parseTXT(Data([90, 65])).isEmpty, "a truncated entry contributes nothing")
        #expect(Discovery.parseTXT(Data()).isEmpty)
    }

    @Test func timeoutRunsItsActionThenThrows() async {
        let fired = expectationFlag()
        await #expect(throws: TimeoutError.self) {
            try await withTimeout(0.05, onTimeout: { fired.set() }) { try await Task.sleep(nanoseconds: 2_000_000_000); return 1 }
        }
        #expect(fired.isSet)
        let value = try? await withTimeout(5, onTimeout: {}) { () -> Int in 42 }
        #expect(value == 42)
    }

    @Test func trustStorePersists() throws {
        let root = try TestSupport.temporaryDirectory("trust")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("peers.json")
        let key = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let fingerprint = Identity.fingerprint(forPublicKey: key)

        let first = TrustStore(file: file)
        #expect(!first.isTrusted(fingerprint))
        #expect(first.trust(TrustedPeer(fingerprint: fingerprint, name: "Bob", publicKey: key)))
        #expect(!first.trust(TrustedPeer(fingerprint: fingerprint, name: "Bobby", publicKey: key)), "already trusted")

        let second = TrustStore(file: file)
        #expect(second.peer(withFingerprint: fingerprint)?.name == "Bobby")
        second.forget(fingerprint: fingerprint)
        #expect(!TrustStore(file: file).isTrusted(fingerprint))
    }

    @Test func aDamagedIdentityIsReportedNotReplaced() throws {
        let root = try TestSupport.temporaryDirectory("identity")
        defer { try? FileManager.default.removeItem(at: root) }
        let created = try Identity.loadOrCreate(in: root)
        #expect(try Identity.loadOrCreate(in: root).fingerprint == created.fingerprint)

        let file = root.appendingPathComponent("identity.key")
        try Data(repeating: 9, count: 31).write(to: file)   // truncated
        #expect(throws: (any Error).self) { _ = try Identity.loadOrCreate(in: root) }
        #expect(try Data(contentsOf: file).count == 31, "the unreadable file must be left for the user to see")
        let permissions = try #require(FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)
        #expect(permissions.intValue & 0o777 == 0o600)
    }

    @Test func integerEncodingRoundTrips() {
        var data = Data()
        data.appendBE(UInt32(0x0102_0304))
        data.appendBE(UInt64(0x0102_0304_0506_0708))
        #expect(data.count == 12)
        #expect(data.readBE(UInt32.self, at: 0) == 0x0102_0304)
        #expect(data.readBE(UInt64.self, at: 4) == 0x0102_0304_0506_0708)
        #expect(hex(Data([0xAB, 0x00, 0x0F])) == "ab000f")

        // Slices keep their original indices; reading must not depend on that.
        let sliced: Data = Data([0xFF, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08]).dropFirst()
        #expect(sliced.startIndex == 1)
        #expect(sliced.readBE(UInt32.self, at: 0) == 0x0102_0304)
        #expect(sliced.readBE(UInt64.self, at: 0) == 0x0102_0304_0506_0708)
    }

    private func expectationFlag() -> Flag { Flag() }
    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return stored }
        func set() { lock.lock(); stored = true; lock.unlock() }
    }
}
