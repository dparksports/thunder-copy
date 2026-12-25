import CryptoKit
import Network
import Testing
import Foundation
@testable import ThunderCopyCore

/// Two coordinators talking to each other over loopback, end to end.
/// Serialised because each test opens its own pair of listeners.
@Suite(.serialized) final class EngineTests {
    private let root: URL
    private let a: Node
    private let b: Node

    init() throws {
        root = try TestSupport.temporaryDirectory("engine")
        (a, b) = try TestSupport.pair(root: root)
    }

    deinit {
        a.coordinator.stop()
        b.coordinator.stop()
        try? FileManager.default.removeItem(at: root)
    }

    private func peer(on node: Node) throws -> Peer {
        try #require(node.coordinator.peers.first)
    }

    private func send(_ urls: [URL], from sender: Node, to receiver: Node) async throws -> (TransferManifest, Completion) {
        let manifest = try ManifestBuilder.build(urls)
        // The sender's peer list is what holds the receiver's address.
        let peer = try peer(on: sender)
        let completion = try await within(90) { try await sender.coordinator.send(manifest, to: peer, reporter: ProgressTracker()) }
        return (manifest, completion)
    }

    private func writeFile(_ name: String, _ text: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    /// A raw connection to `node`'s listener, for speaking the protocol by hand.
    private func connectTo(_ node: Node) async throws -> Connection {
        let other = node === b ? a : b
        let port = try #require(other.coordinator.peers.first.flatMap { Int($0.id.split(separator: ":").last ?? "") })
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let connection = Connection(NWConnection(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(port))!), using: parameters))
        try await connection.waitUntilReady()
        return connection
    }

    // MARK: Transfers

    @Test func folderTreeArrivesIntactWithMetadata() async throws {
        let source = root.appendingPathComponent("source", isDirectory: true)
        try TestSupport.sampleTree(at: source)

        var codes: [String?] = []
        b.onOffer = { offer in
            codes.append(offer.pairingCode)
            #expect(offer.peer.name == "A")
            #expect(offer.info.folders == 4)
            #expect(offer.info.files == 4)
            #expect(offer.info.links == 1)
            return .accept(destination: self.b.destination)
        }

        let (_, completion) = try await send([source], from: a, to: b)

        #expect(completion.results.count == 9)
        for result in completion.results {
            if case .failed(let reason) = result.outcome { Issue.record("item \(result.id) failed: \(reason)") }
        }
        #expect(TestSupport.everything(under: b.destination) == [
            "source", "source/Photos", "source/Photos/2024", "source/Photos/2024/big.bin", "source/Photos/2024/notes.txt",
            "source/Photos/empty folder", "source/Photos/empty.txt", "source/Photos/latest", "source/top.txt",
        ])

        let inbox = b.destination.appendingPathComponent("source", isDirectory: true)
        let original = try TestSupport.digest(of: source.appendingPathComponent("Photos/2024/big.bin"))
        let received = try TestSupport.digest(of: inbox.appendingPathComponent("Photos/2024/big.bin"))
        #expect(original == received)
        #expect(try Data(contentsOf: inbox.appendingPathComponent("Photos/2024/notes.txt")) == Data("héllo wörld\n".utf8))
        #expect(try Data(contentsOf: inbox.appendingPathComponent("Photos/empty.txt")).count == 0)

        // The link stays a link to the same target.
        let linkTarget = FileIO.readLink(atPath: inbox.appendingPathComponent("Photos/latest").path)
        #expect(linkTarget == source.appendingPathComponent("Photos/2024/big.bin").path)

        // Dates, permissions and tags come along.
        let notesPath = inbox.appendingPathComponent("Photos/2024/notes.txt").path
        let notes = try FileIO.stat(notesPath)
        #expect(notes.st_mode & 0o777 == 0o600)
        #expect(FileIO.nanoseconds(notes.st_mtimespec) == 1_600_000_000_000_000_000)
        #expect(FileIO.readXattrs(atPath: notesPath).first { $0.name == "com.apple.metadata:_kMDItemUserTags" }?.value == Data("Blue\n".utf8))
        let folder = try FileIO.stat(inbox.appendingPathComponent("Photos/2024").path)
        #expect(folder.st_mode & 0o777 == 0o750)

        // First contact showed a code and paired the two Macs.
        #expect(codes.count == 1)
        #expect(codes[0] != nil)
        #expect(a.coordinator.trustStore.isTrusted(b.coordinator.identity.fingerprint))
        #expect(b.coordinator.trustStore.isTrusted(a.coordinator.identity.fingerprint))
    }

    @Test func secondTransferNeedsNoCode() async throws {
        var codes: [String?] = []
        b.onOffer = { offer in codes.append(offer.pairingCode); return .accept(destination: self.b.destination) }
        _ = try await send([try writeFile("first.txt", "1")], from: a, to: b)
        _ = try await send([try writeFile("second.txt", "2")], from: a, to: b)
        #expect(codes.count == 2)
        #expect(codes[0] != nil, "first contact shows a code")
        #expect(codes[1] == nil, "a trusted Mac needs no code")
    }

    @Test func existingFileIsNeverOverwritten() async throws {
        let existing = b.destination.appendingPathComponent("report.txt")
        try FileManager.default.createDirectory(at: b.destination, withIntermediateDirectories: true)
        try Data("the original".utf8).write(to: existing)
        let incoming = try writeFile("report.txt", "the new one")

        _ = try await send([incoming], from: a, to: b)

        #expect(try Data(contentsOf: existing) == Data("the original".utf8))
        #expect(try Data(contentsOf: b.destination.appendingPathComponent("report 2.txt")) == Data("the new one".utf8))
    }

    @Test func sendingTheSameFileTwiceKeepsBothCopies() async throws {
        let incoming = try writeFile("song.txt", "la")
        _ = try await send([incoming], from: a, to: b)
        _ = try await send([incoming], from: a, to: b)
        #expect(TestSupport.everything(under: b.destination) == ["song 2.txt", "song.txt"])
    }

    @Test func declinedTransferWritesNothingAndDoesNotPair() async throws {
        let incoming = try writeFile("private.txt", "secret")
        b.onOffer = { _ in .decline(.byUser) }

        var caught: TransferError?
        do { _ = try await send([incoming], from: a, to: b) } catch let error as TransferError { caught = error }
        #expect(caught == .peerDeclined(.byUser))
        #expect(!FileManager.default.fileExists(atPath: b.destination.appendingPathComponent("private.txt").path))
        #expect(!a.coordinator.trustStore.isTrusted(b.coordinator.identity.fingerprint))
    }

    @Test func offerWithUnsafePathIsRejectedBeforeTheUserIsAsked() async throws {
        let outside = root.appendingPathComponent("outside.txt")
        let offer = Offer(protocolVersion: Handshake.protocolVersion, transferID: UUID().uuidString,
                          items: [ManifestItem(id: 0, path: ["..", "outside.txt"], kind: .file, size: 5, modifiedNs: 0)],
                          info: TransferInfo(files: 1, bytes: 5), manifestDigest: randomBytes(32))
        b.coordinator.consent = { _ in
            Issue.record("an unsafe offer must never reach the user")
            return .decline(.byUser)
        }

        let connection = try await connectTo(b)
        _ = try await Handshake.initiator(connection, identity: a.coordinator.identity, deviceName: "A",
                                          expectedPeerKey: nil, trustStore: a.coordinator.trustStore)
        try await connection.sendRecord(type: RecordType.message, payload: try Message.offer(offer).encoded())
        // The refusal comes back as a decline, and the connection is closed.
        let reply = try await withTimeout(10, onTimeout: { [connection] in await connection.close() }) { try await connection.receiveRecord() }
        let decision = try Message.decode(reply.payload)
        if decision != .declined(.invalid) {
            Issue.record("reply was \(decision) (payload: \(String(decoding: reply.payload, as: UTF8.self).prefix(200)))")
        }
        #expect(decision == .declined(.invalid))
        await connection.close()

        try await TestSupport.waitUpTo(5, "the rejected offer to be recorded") { self.b.outcomes[offer.transferID] != nil }
        #expect(!FileManager.default.fileExists(atPath: outside.path))
        #expect(!FileManager.default.fileExists(atPath: b.destination.appendingPathComponent("..").appendingPathComponent("outside.txt").path))
    }

    @Test func interruptedTransferResumesOnRetry() async throws {
        // Large enough that a loopback transfer can't finish before the test cuts the cable.
        let big = try Self.writtenFile(root.appendingPathComponent("big.bin"), megabytes: 512)
        b.onOffer = { _ in .accept(destination: self.b.destination) }

        // Watch the partial file on disk and cut the connection once data is flowing.
        let part = b.destination.appendingPathComponent("big.bin" + FileIO.partSuffix)
        let watcher = Task {
            while !Task.isCancelled {
                if let status = try? FileIO.stat(part.path), UInt64(max(0, status.st_size)) >= 4 * 1024 * 1024 {
                    self.b.coordinator.simulateConnectionDrop()
                    return
                }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        defer { watcher.cancel() }

        var caught: TransferError?
        do { _ = try await send([big], from: a, to: b) } catch let error as TransferError { caught = error }
        guard case .connectionFailed = caught else {
            Issue.record("expected a lost connection, got \(String(describing: caught))")
            return
        }

        // What arrived is kept under a partial name and recorded as interrupted.
        let size = (try? FileIO.stat(part.path)).map { UInt64(max(0, $0.st_size)) } ?? 0
        #expect(size > 0 && size < 512 * 1024 * 1024)
        let allInterrupted = b.outcomes.values.allSatisfy(\.isInterrupted)
        #expect(allInterrupted)

        // The interrupted attempt must have left a resumable record behind.
        let records = ReceiveStateStore(destination: b.destination).all()
        #expect(records.count == 1, "pending records after interruption: \(records.map { state in state.items.map { "\($0.id): \($0.done)/\($0.size)" } })")

        // Trying again continues instead of starting over.
        let manifest2 = try ManifestBuilder.build([big])
        let store2 = ReceiveStateStore(destination: b.destination)
        let stored = store2.all()
        #expect(stored.count == 1, "records: \(stored.map { "\($0.transferID) digest=\($0.manifestDigest) sender=\($0.senderFingerprint) items=\($0.items.map { "\($0.id):\($0.done)/\($0.size)" })" })")
        if let record = stored.first {
            #expect(record.manifestDigest == manifest2.digest, "digest differs")
            #expect(record.senderFingerprint == a.coordinator.identity.fingerprint, "sender differs")
            #expect(record.items.count == manifest2.items.count, "item count differs")
        }
        let resumable = store2.find(digest: manifest2.digest, senderFingerprint: a.coordinator.identity.fingerprint)
        #expect(resumable != nil, "find() must locate the pending record")

        let peer2 = try peer(on: a)
        let sender = a
        let completion = try await within(90) { try await sender.coordinator.send(manifest2, to: peer2, reporter: ProgressTracker()) }
        // Dictionary values are unordered: look the start up by the retry's own transfer ID.
        let resumed = b.starts[manifest2.transferID]
        #expect(resumed != nil, "the retry never started")
        #expect(resumed?.isResume == true, "the retry should have continued the earlier attempt")
        #expect((resumed?.reporter.latest.bytesDone ?? 0) > 0)
        #expect(completion.results.count == 1)
        for result in completion.results {
            if case .failed(let why) = result.outcome { Issue.record("the retry's item failed: \(why)") }
        }
        let expected = try TestSupport.digest(of: big)
        let actual = try TestSupport.digest(of: b.destination.appendingPathComponent("big.bin"))
        #expect(expected == actual)
        #expect(TestSupport.everything(under: b.destination) == ["big.bin"])
    }

    @Test func senderCancellingLeavesNothingBehind() async throws {
        let big = try Self.writtenFile(root.appendingPathComponent("cancel.bin"), megabytes: 512)
        b.onOffer = { _ in .accept(destination: self.b.destination) }
        let manifest = try ManifestBuilder.build([big])
        let peer = try peer(on: a)

        let sending = Task { try await self.a.coordinator.send(manifest, to: peer, reporter: ProgressTracker()) }
        // Cancel once the receiver is visibly storing bytes, so the cancel lands mid-transfer.
        try await TestSupport.waitUpTo(30, "the receiver to start storing bytes") {
            !self.b.starts.isEmpty
                && (try? FileIO.stat(self.b.destination.appendingPathComponent("cancel.bin" + FileIO.partSuffix).path))
                    .map { $0.st_size >= 4 * 1024 * 1024 } == true
        }
        a.coordinator.cancelSend()

        var caught: TransferError?
        do { _ = try await sending.value } catch let error as TransferError { caught = error }
        #expect(caught == .cancelled)
        try await TestSupport.waitUpTo(15, "the receiver to finish") { !self.b.outcomes.isEmpty }
        let allCancelled = b.outcomes.values.allSatisfy(\.isCancelled)
        #expect(allCancelled)
        #expect(!TestSupport.everything(under: b.destination).contains { $0.contains("cancel.bin") })
    }

    /// A deterministic file of `megabytes` megabytes, written in blocks.
    static func writtenFile(_ url: URL, megabytes: Int) throws -> URL {
        let block = Data((0..<(4 * 1024 * 1024)).map { UInt8(truncatingIfNeeded: ($0 >> 9) &* 31 &+ ($0 & 0xFF)) })
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        for _ in 0..<(megabytes / 4) { try handle.write(contentsOf: block) }
        return url
    }
}

extension Message: Equatable {
    public static func == (lhs: Message, rhs: Message) -> Bool {
        guard let l = try? lhs.encoded(), let r = try? rhs.encoded() else { return false }
        return l == r
    }
}
