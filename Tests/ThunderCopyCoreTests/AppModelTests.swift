import Foundation
import Testing
@testable import ThunderCopyCore

/// Two app models, as two windows on two Macs, talking over loopback.
@Suite(.serialized) @MainActor final class AppModelTests {
    nonisolated(unsafe) private var root: URL?
    nonisolated(unsafe) private var suites: [String] = []

    init() throws {
        root = try TestSupport.temporaryDirectory("appmodel")
    }

    deinit {
        for suite in suites { UserDefaults.standard.removePersistentDomain(forName: suite) }
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private struct Pair {
        let sender: AppModel
        let receiver: AppModel
        let inbox: URL
    }

    private func makePair() throws -> Pair {
        let root = try #require(root)
        let portA = try TestSupport.freePort(), portB = try TestSupport.freePort()
        let inbox = root.appendingPathComponent("inbox", isDirectory: true)
        let a = try model("A", port: portA, root: root, knows: .init(name: "B", host: "127.0.0.1", port: portB))
        let b = try model("B", port: portB, root: root, knows: .init(name: "A", host: "127.0.0.1", port: portA))
        b.setDestination(inbox)
        a.start()
        b.start()
        return Pair(sender: a, receiver: b, inbox: inbox)
    }

    private func model(_ name: String, port: UInt16, root: URL, knows other: DirectPeer) throws -> AppModel {
        // Each Mac keeps its own settings, as two machines would.
        let suiteName = "thundercopy.tests.\(name).\(port)"
        suites.append(suiteName)
        let suite = UserDefaults(suiteName: suiteName)!
        var configuration = AppModel.Configuration()
        configuration.dataDirectory = root.appendingPathComponent("data-\(name)-\(port)", isDirectory: true)
        configuration.defaults = suite
        configuration.listenPort = port
        configuration.restrictToLoopback = true
        configuration.advertise = false
        configuration.directPeers = [other]
        configuration.linkMonitoring = false
        let model = try AppModel(configuration: configuration)
        model.settings.deviceName = name
        return model
    }

    private func write(_ name: String, _ text: String) throws -> URL {
        let url = try #require(root).appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func send(_ file: URL, from sender: AppModel) async throws {
        sender.addSelection([file])
        try await waitUntil(10, "the selection to be measured") { sender.selectionManifest != nil }
        let peer = try #require(sender.peers.first)
        sender.send(to: peer)
    }

    // MARK: The whole flow

    @Test func aSendRunsFromClickToReceipt() async throws {
        let pair = try makePair()
        try await waitUntil(10, "the sender to see the other Mac") { pair.sender.peers.count == 1 }
        #expect(pair.sender.connection.title == "B is ready")

        try await send(try write("hello.txt", "hello"), from: pair.sender)

        // First contact: the other Mac is asked, with a code to compare.
        try await waitUntil(15, "the request to appear") { pair.receiver.incomingRequest != nil }
        let request = try #require(pair.receiver.incomingRequest)
        #expect(request.pairingCode != nil)
        #expect(request.names == ["hello.txt"])
        #expect(request.destination.path == pair.inbox.path)
        #expect(request.canAccept)
        try await waitUntil(10, "the sender to be waiting") { pair.sender.outgoing?.isWaitingForAnswer == true }
        #expect(pair.sender.outgoing?.pairingCode == request.pairingCode)

        pair.receiver.acceptIncoming()
        #expect(pair.receiver.incomingRequest == nil, "the sheet goes away as soon as it's answered")
        try await waitUntil(20, "the file to arrive") { pair.receiver.incoming?.stage == .received }
        try await waitUntil(10, "the sender to be told") { pair.sender.outgoing?.stage == .sent }
        #expect(try Data(contentsOf: pair.inbox.appendingPathComponent("hello.txt")) == Data("hello".utf8))
        #expect(pair.receiver.incoming?.revealURL.path == pair.inbox.appendingPathComponent("hello.txt").path)

        // Both Macs are paired now, so the code never comes back.
        try await waitUntil(5, "the trust lists to update") {
            pair.sender.trusted.count == 1 && pair.receiver.trusted.count == 1
        }
        let firstCard = pair.receiver.incoming
        try await send(try write("again.txt", "again"), from: pair.sender)
        try await waitUntil(15, "the second request") { pair.receiver.incomingRequest != nil }
        #expect(pair.receiver.incomingRequest?.pairingCode == nil)
        pair.receiver.acceptIncoming()
        try await waitUntil(20, "the second file") { pair.receiver.incoming?.stage == .received && pair.receiver.incoming !== firstCard }
        // The finished card from the first send didn't have to be dismissed first.
        #expect(pair.sender.outgoing?.headline == "Sent to B")
    }

    @Test func decliningTellsTheSenderAndKeepsNothing() async throws {
        let pair = try makePair()
        try await waitUntil(10, "the sender to see the other Mac") { pair.sender.peers.count == 1 }
        try await send(try write("private.txt", "secret"), from: pair.sender)
        try await waitUntil(15, "the request") { pair.receiver.incomingRequest != nil }

        pair.receiver.declineIncoming()
        try await waitUntil(15, "the sender to be told") { pair.sender.outgoing?.isFinished == true }
        let problem = try #require(pair.sender.outgoing?.failure)
        #expect(problem.title == "The files were declined on the other Mac.")
        #expect(!problem.canRetry)
        #expect(pair.receiver.incoming == nil, "a declined offer never gets a progress card")
        #expect(TestSupport.everything(under: pair.inbox).isEmpty)
        #expect(pair.sender.trusted.isEmpty, "declining doesn't pair the Macs")
    }

    @Test func anUnansweredRequestIsDeclinedForTheSender() async throws {
        let pair = try makePair()
        pair.receiver.requestTimeout = .milliseconds(300)
        try await waitUntil(10, "the sender to see the other Mac") { pair.sender.peers.count == 1 }
        try await send(try write("ignored.txt", "x"), from: pair.sender)

        try await waitUntil(15, "the sender to be told") { pair.sender.outgoing?.isFinished == true }
        #expect(pair.sender.outgoing?.failure?.title == "Nobody answered on the other Mac.")
        #expect(pair.receiver.incomingRequest == nil)
    }

    @Test func trustedMacsCanSkipTheQuestion() async throws {
        let pair = try makePair()
        try await waitUntil(10, "the sender to see the other Mac") { pair.sender.peers.count == 1 }
        try await send(try write("first.txt", "1"), from: pair.sender)
        try await waitUntil(15, "the first request") { pair.receiver.incomingRequest != nil }
        pair.receiver.acceptIncoming()
        try await waitUntil(20, "the first file") { pair.receiver.incoming?.stage == .received }

        // With the setting on, a paired Mac's next send starts without a sheet.
        pair.receiver.setAcceptsFromTrustedAutomatically(true)
        pair.receiver.dismissIncoming()
        try await send(try write("second.txt", "2"), from: pair.sender)
        try await waitUntil(20, "the second file") { pair.receiver.incoming?.stage == .received }
        #expect(pair.receiver.incomingRequest == nil)
        #expect(try Data(contentsOf: pair.inbox.appendingPathComponent("second.txt")) == Data("2".utf8))
    }

    @Test func cancellingSaysWhoStoppedIt() async throws {
        let pair = try makePair()
        try await waitUntil(10, "the sender to see the other Mac") { pair.sender.peers.count == 1 }
        let big = try EngineTests.writtenFile(try #require(root).appendingPathComponent("big.bin"), megabytes: 512)
        try await send(big, from: pair.sender)
        try await waitUntil(15, "the request") { pair.receiver.incomingRequest != nil }
        pair.receiver.acceptIncoming()
        try await waitUntil(30, "bytes to be moving") { (pair.receiver.incoming?.progress.bytesDone ?? 0) > 0 }

        pair.sender.cancelSending()
        try await waitUntil(15, "the sender to stop") { pair.sender.outgoing?.isFinished == true }
        try await waitUntil(15, "the receiver to stop") { pair.receiver.incoming?.isFinished == true }
        if case .cancelled = pair.sender.outgoing?.stage {} else { Issue.record("sender stage: \(String(describing: pair.sender.outgoing?.stage))") }
        #expect(pair.sender.outgoing?.headline == "Sending cancelled")
        #expect(pair.receiver.incoming?.headline == "Stopped on the other Mac.")
    }

    @Test func theReceiverCanStopItToo() async throws {
        let pair = try makePair()
        try await waitUntil(10, "the sender to see the other Mac") { pair.sender.peers.count == 1 }
        let big = try EngineTests.writtenFile(try #require(root).appendingPathComponent("big.bin"), megabytes: 512)
        try await send(big, from: pair.sender)
        try await waitUntil(15, "the request") { pair.receiver.incomingRequest != nil }
        pair.receiver.acceptIncoming()
        try await waitUntil(30, "bytes to be moving") { (pair.receiver.incoming?.progress.bytesDone ?? 0) > 0 }

        pair.receiver.cancelReceiving()
        try await waitUntil(15, "the receiver to stop") { pair.receiver.incoming?.isFinished == true }
        try await waitUntil(15, "the sender to stop") { pair.sender.outgoing?.isFinished == true }
        #expect(pair.receiver.incoming?.headline == "Receiving cancelled")
        #expect(pair.sender.outgoing?.headline == "The transfer was stopped on the other Mac.")
    }

    @Test func droppingOnAMacSendsStraightAway() async throws {
        let pair = try makePair()
        try await waitUntil(10, "the sender to see the other Mac") { pair.sender.peers.count == 1 }
        let peer = try #require(pair.sender.peers.first)

        pair.sender.drop([try write("dropped.txt", "drop")], on: peer)
        try await waitUntil(15, "the request") { pair.receiver.incomingRequest != nil }
        pair.receiver.acceptIncoming()
        try await waitUntil(20, "the file") { pair.receiver.incoming?.stage == .received }
        #expect(try Data(contentsOf: pair.inbox.appendingPathComponent("dropped.txt")) == Data("drop".utf8))
    }

    @Test func aRequestBiggerThanTheDiskIsBlockedBeforeAccepting() throws {
        let model = try model("R", port: 1, root: try #require(root), knows: .init(name: "x", host: "127.0.0.1", port: 1))
        let folder = try TestSupport.temporaryDirectory("request")
        defer { try? FileManager.default.removeItem(at: folder) }
        let request = model.debugMakeRequest(peer: PeerIdentity(fingerprint: "ab", name: "A", publicKey: randomBytes(32)),
                                              info: TransferInfo(files: 1, bytes: UInt64.max), destination: folder)
        #expect(!request.canAccept)
        #expect(request.status.message?.contains("more is needed") == true)

        // A file where the default folder belongs doesn't block the first run.
        try Data("the command-line tool".utf8).write(to: folder.appendingPathComponent("ThunderCopy"))
        #expect(SettingsStore.preferredDefault(in: folder).lastPathComponent == "ThunderCopy Received")
        #expect(DestinationCheck.evaluate(folder.appendingPathComponent("ThunderCopy")).problem == .notAFolder)
        #expect(SettingsStore.preferredDefault(in: folder.appendingPathComponent("elsewhere", isDirectory: true)).lastPathComponent == "ThunderCopy")
    }

    // MARK: The status line

    @Test func theStatusLineSaysWhatToDoNext() {
        var mac = LinkSnapshot()
        mac.thunderboltPorts = ["en1"]
        let cableless = ConnectionPresentation.make(link: mac, peers: [], problem: nil, listening: true)
        #expect(cableless.title == "Looking for the other Mac…")
        #expect(cableless.tone == .warning)
        #expect(cableless.detail.contains("cable"))

        mac.cableConnected = true
        #expect(ConnectionPresentation.make(link: mac, peers: [], problem: nil, listening: true).title == "Cable connected.")

        let peer = Peer(id: "p", name: "Bob’s Mac mini", link: .thunderbolt, fingerprint: "ab", endpoint: .hostPort(host: "1.2.3.4", port: 1), interface: nil)
        let ready = ConnectionPresentation.make(link: mac, peers: [peer], problem: nil, listening: true)
        #expect(ready.title == "Bob’s Mac mini is ready")
        #expect(ready.detail == "Connected with a Thunderbolt cable.")
        let laptopOnly = ConnectionPresentation.make(link: mac, peers: [Peer(id: "w", name: "Alice", link: .wifi, fingerprint: nil,
                                                                           endpoint: .hostPort(host: "10.0.0.7", port: 1), interface: nil)],
                                                     problem: nil, listening: true)
        #expect(laptopOnly.detail == "Connected over Wi‑Fi.")
        #expect(ready.tone == .good)

        let denied = ConnectionPresentation.make(link: LinkSnapshot(), peers: [], problem: .localNetworkDenied, listening: true)
        #expect(denied.tone == .critical)
        #expect(denied.action?.url == ConnectionPresentation.localNetworkSettings)

        let plain = ConnectionPresentation.make(link: LinkSnapshot(), peers: [], problem: nil, listening: true)
        #expect(plain.detail.contains("no Thunderbolt ports"))

        #expect(ConnectionPresentation.make(link: LinkSnapshot(), peers: [], problem: nil, listening: false).title == "Starting…")
    }

    @Test func theChecklistOnlyListsWhatStillNeedsDoing() {
        var mac = LinkSnapshot()
        mac.thunderboltBridges = ["bridge0"]
        let steps = SetupStep.make(link: mac, peers: [], problem: nil, listening: true)
        #expect(steps.map(\.id) == ["cable", "open"])
        #expect(steps[0].state == .waiting)

        mac.cableConnected = true
        #expect(SetupStep.make(link: mac, peers: [], problem: nil, listening: true)[0].state == .done)

        let denied = SetupStep.make(link: mac, peers: [], problem: .localNetworkDenied, listening: true)
        #expect(denied.last?.state == .needsAttention)
        #expect(denied.last?.action != nil)

        // A Mac without Thunderbolt ports isn't told about cables, and found Macs end the checklist.
        #expect(SetupStep.make(link: LinkSnapshot(), peers: [], problem: nil, listening: true).map(\.id) == ["open"])
        #expect(SetupStep.make(link: mac, peers: [Peer(id: "p", name: "B", link: .wifi, fingerprint: nil, endpoint: .hostPort(host: "127.0.0.1", port: 1), interface: nil)], problem: nil, listening: true).isEmpty)
    }

    // MARK: Words and numbers

    @Test func sizesAndSpeedsReadLikeFinder() {
        #expect(Format.bytes(999) == "999 bytes")
        #expect(Format.bytes(1_500) == "2 KB")
        #expect(Format.bytes(3_400_000_000) == "3.4 GB")
        #expect(Format.speed(812_000_000) == "812 MB/s")
        #expect(Format.speed(nil) == "")
        #expect(Format.speed(10) == "")
        #expect(Format.timeRemaining(1) == "Finishing…")
        #expect(Format.timeRemaining(45) == "About 45 seconds remaining")
        #expect(Format.timeRemaining(90) == "About 2 minutes remaining")
        #expect(Format.timeRemaining(7_200) == "About 2 hours remaining")
        #expect(Format.items(TransferInfo(files: 128, folders: 3)) == "3 folders and 128 files")
        #expect(Format.items(TransferInfo(files: 1)) == "1 file")
        #expect(Format.pairingCode("294816") == "294 816")
        #expect(Format.list(["Photos", "Notes", "a", "b", "c"]) == "Photos, Notes, a and 2 more")
        #expect(Format.list(["Photos", "Notes"]) == "Photos and Notes")
        #expect(Format.deviceSymbol(model: "macstudio", name: "Workstation") == "macstudio")
        #expect(Format.deviceSymbol(model: "macmini", name: "Server") == "macmini")
        #expect(Format.deviceSymbol(model: "macbook", name: "Laptop") == "macbook")
        #expect(Format.deviceSymbol(model: "imac", name: "Desk") == "desktopcomputer")
        #expect(Format.deviceSymbol(model: "macpro", name: "Tower") == "macpro.gen3")
        #expect(Format.deviceSymbol(model: nil, name: "Bob’s Mac mini") == "macmini")
        #expect(Format.deviceSymbol(model: nil, name: "Alice’s MacBook Pro") == "macbook")
        #expect(Format.deviceSymbol(model: nil, name: "Studio Desk Mac Studio") == "macstudio")
        #expect(Format.deviceSymbol(model: nil, name: "Unknown Host") == "laptopcomputer")
    }

    @Test func deviceModelClassNormalizesAndRoundTripsInTXT() {
        #expect(Discovery.normalizeDeviceClass("MacBook Pro (14-inch, M4)") == "macbook")
        #expect(Discovery.normalizeDeviceClass("Mac mini (2024)") == "macmini")
        #expect(Discovery.normalizeDeviceClass("Mac Studio (M2 Ultra)") == "macstudio")
        #expect(Discovery.normalizeDeviceClass("iMac (24-inch)") == "imac")
        #expect(Discovery.normalizeDeviceClass("MacPro7,1") == "macpro")
        #expect(Discovery.normalizeDeviceClass("Unknown") == nil)

        let data = Discovery.txtData(["id": "abcd", "v": "1", "m": "macstudio"])
        let parsed = Discovery.parseTXT(data)
        #expect(parsed["m"] == "macstudio")
    }

    @Test func soundPreferenceDefaultsOnAndPersists() throws {
        let suiteName = "thundercopy.tests.sounds.\(UUID().uuidString)"
        suites.append(suiteName)
        let suite = try #require(UserDefaults(suiteName: suiteName))
        let settings = SettingsStore(defaults: suite)
        #expect(settings.playsSounds == true)
        settings.playsSounds = false
        #expect(settings.playsSounds == false)
    }

    @Test func activeTransferProgressCombinesDirectionsAndFiresEvents() async throws {
        let pair = try makePair()
        try await waitUntil(10, "the sender to see the other Mac") { pair.sender.peers.count == 1 }
        #expect(pair.sender.activeTransferProgress == nil)

        var senderEvents: [String] = []
        var receiverEvents: [String] = []
        pair.sender.onEvent = { event in
            if case .sent(let peer, _) = event { senderEvents.append("sent:\(peer)") }
        }
        pair.receiver.onEvent = { event in
            switch event {
            case .incomingRequest(let peer, _): receiverEvents.append("request:\(peer)")
            case .received(let peer, _, _): receiverEvents.append("received:\(peer)")
            default: break
            }
        }

        try await send(try write("event-test.txt", "hello world"), from: pair.sender)
        try await waitUntil(15, "the request") { pair.receiver.incomingRequest != nil }
        #expect(pair.sender.activeTransferProgress != nil)
        let senderName = pair.sender.coordinator.deviceName
        #expect(receiverEvents.contains("request:\(senderName)"))

        pair.receiver.acceptIncoming()
        try await waitUntil(20, "transfer completion") {
            pair.receiver.incoming?.stage == .received && pair.sender.outgoing?.stage == .sent
        }
        #expect(pair.sender.activeTransferProgress == nil)
        #expect(pair.receiver.activeTransferProgress == nil)
        #expect(senderEvents.contains("sent:B"))
        #expect(receiverEvents.contains("received:\(senderName)"))
    }

    @Test func unencryptedWiredTransferRequiresBothSidesAndVerifiesFiles() async throws {
        let pair = try makePair()
        try await waitUntil(10, "the sender to see the other Mac") { pair.sender.peers.count == 1 }

        // Sender opts in, receiver does NOT -> must stay encrypted (no silent downgrade).
        pair.sender.setUnencryptedOnWired(true)
        #expect(pair.sender.settings.unencryptedOnWired == true)
        #expect(pair.receiver.settings.unencryptedOnWired == false)

        try await send(try write("still-encrypted.txt", "encrypted payload"), from: pair.sender)
        try await waitUntil(15, "first request") { pair.receiver.incomingRequest != nil }
        #expect(pair.receiver.incomingRequest?.requestsUnencrypted == true)
        pair.receiver.acceptIncoming()
        try await waitUntil(20, "first transfer") {
            pair.receiver.incoming?.stage == .received && pair.sender.outgoing?.stage == .sent
        }
        #expect(pair.receiver.incoming?.isUnencrypted == false)
        #expect(try Data(contentsOf: pair.inbox.appendingPathComponent("still-encrypted.txt")) == Data("encrypted payload".utf8))

        // Both sides opt in -> streams without AES-GCM and still SHA-256 verifies the file.
        pair.receiver.setUnencryptedOnWired(true)
        pair.sender.dismissOutgoing()
        pair.receiver.dismissIncoming()

        let payload = String(repeating: "ThunderCopy-BareMetal-", count: 4096)
        try await send(try write("bare-metal.txt", payload), from: pair.sender)
        try await waitUntil(15, "second request") { pair.receiver.incomingRequest != nil }
        pair.receiver.acceptIncoming()
        try await waitUntil(20, "second transfer") {
            pair.receiver.incoming?.stage == .received && pair.sender.outgoing?.stage == .sent
        }
        #expect(pair.receiver.incoming?.isUnencrypted == true)
        #expect(try Data(contentsOf: pair.inbox.appendingPathComponent("bare-metal.txt")) == Data(payload.utf8))
    }

    @Test func failuresComeWithSomethingToDo() {
        #expect(TransferError.connectionFailed("Broken pipe").presentation.title == "The connection to the other Mac was lost.")
        #expect(TransferError.peerDeclined(.busy).presentation.canRetry)
        #expect(!TransferError.identityMismatch.presentation.canRetry)
        #expect(TransferError.unreadable("secret.txt").presentation.title == "secret.txt couldn't be read.")
        // The raw network wording never reaches the screen.
        #expect(!TransferError.connectionFailed("Network.NWError error 32").presentation.title.contains("NWError"))
    }

    @Test func theSpeedSettlesAndStartsOverOnRetry() {
        var estimator = SpeedEstimator()
        estimator.record(bytesDone: 0, at: 0)
        estimator.record(bytesDone: 1_000_000, at: 0.1)
        #expect(estimator.bytesPerSecond == nil, "no reading from a quarter second that includes the handshake")
        estimator.record(bytesDone: 5_000_000, at: 0.5)
        #expect(abs((estimator.bytesPerSecond ?? 0) - 10_000_000) < 1)
        #expect(abs((estimator.remaining(bytesDone: 5_000_000, total: 15_000_000) ?? 0) - 1) < 0.01)
        estimator.record(bytesDone: 100, at: 0.6)
        #expect(estimator.bytesPerSecond == nil)
    }

    @Test func aDestinationIsCheckedForReal() throws {
        let folder = try TestSupport.temporaryDirectory("dest")
        defer { try? FileManager.default.removeItem(at: folder) }
        let ok = DestinationCheck.evaluate(folder, requiredBytes: 1_000)
        #expect(ok.isReady)
        #expect(ok.freeBytes ?? 0 > 1_000)

        if let free = ok.freeBytes {
            // Ask for a terabyte more than the disk has. Free space drifts while other
            // processes write, so the shortfall is checked to within a gigabyte.
            let terabyte: UInt64 = 1_000_000_000_000
            let short = DestinationCheck.evaluate(folder.appendingPathComponent("new", isDirectory: true), requiredBytes: free &+ terabyte)
            guard case .notEnoughSpace(let shortBy) = short.problem, (terabyte &- 1_000_000_000...terabyte).contains(shortBy) else {
                Issue.record("expected to be a terabyte short, got \(String(describing: short.problem))")
                return
            }
            #expect(short.message?.contains("more is needed") == true)
        }

        let file = folder.appendingPathComponent("a-file")
        try Data().write(to: file)
        #expect(DestinationCheck.evaluate(file).problem == .notAFolder)

        let locked = folder.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o500])
        #expect(DestinationCheck.evaluate(locked).problem == .notWritable)
    }
}

/// Polls on the main actor, since everything it waits for lives there.
@MainActor
private func waitUntil(_ seconds: TimeInterval, _ what: String, until condition: @MainActor () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition() {
        if Date() > deadline {
            Issue.record("timed out waiting for \(what)")
            throw TimeoutError()
        }
        try await Task.sleep(for: .milliseconds(20))
    }
}
