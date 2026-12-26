import Foundation
import Network

/// What the receiving Mac is being offered, before it decides.
public struct IncomingOffer: Sendable {
    public let transferID: String
    public let peer: PeerIdentity
    public let info: TransferInfo
    /// Six digits when this Mac doesn't yet trust the sender; nil otherwise.
    public let pairingCode: String?
    public let manifestDigest: Data
    /// True when the sender requested unencrypted wired streaming.
    public let requestsUnencrypted: Bool
    /// What the person on this Mac is being asked to take, by name: "Photos", "report.pdf".
    public var topLevelNames: [String] { items.map(\.name) }
    private let items: [ManifestItem]

    init(transferID: String, peer: PeerIdentity, info: TransferInfo, pairingCode: String?, manifestDigest: Data,
         items: [ManifestItem], requestsUnencrypted: Bool = false) {
        self.transferID = transferID
        self.peer = peer
        self.info = info
        self.pairingCode = pairingCode
        self.manifestDigest = manifestDigest
        self.items = items.filter { $0.path.count == 1 }
        self.requestsUnencrypted = requestsUnencrypted
    }
}

public enum ConsentDecision: Sendable {
    case accept(destination: URL, allowUnencrypted: Bool = false)
    case decline(DeclineReason)
}

/// How a send is going, for the sender's screen.
public enum SendPhase: Hashable, Sendable {
    case connecting
    case waitingForAcceptance(code: String?, peerName: String)
    case streaming(link: LinkKind, unencrypted: Bool)
}

public struct ReceiveStart {
    public let transferID: String
    public let peer: PeerIdentity
    public let info: TransferInfo
    public let reporter: ProgressTracker
    /// This offer continued an earlier, interrupted one.
    public let isResume: Bool
    public let destination: URL
    public let isUnencrypted: Bool
}

public enum ReceiveOutcome: Sendable {
    case completed(Completion)
    /// The connection dropped before the end; the same Mac trying again continues from here.
    case interrupted
    /// Stopped by the user on this Mac, or by the sender.
    case cancelled
    case failed(TransferError, canResume: Bool)
}

/// Owns listening, discovery and transfers. The UI drives it and is driven by its callbacks.
public final class Coordinator: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var dataDirectory: URL
        public var deviceName: String
        public var listenPort: UInt16?
        public var restrictToLoopback = false
        public var advertise = true
        public var directPeers: [DirectPeer] = []
        /// For testing on a single Mac: this interface stands in for the Thunderbolt bridge.
        public var interfaceOverride: String?
        /// Where partial receives older than a day are cleaned up.
        public var defaultDestination: URL?
        /// Link monitoring polls IOKit and SystemConfiguration; tests that don't
        /// need Thunderbolt state turn it off so they never touch IOKit.
        public var linkMonitoring = true

        public init(dataDirectory: URL, deviceName: String, listenPort: UInt16? = nil) {
            self.dataDirectory = dataDirectory
            self.deviceName = deviceName
            self.listenPort = listenPort
        }
    }

    public let identity: Identity
    public let trustStore: TrustStore
    public let linkMonitor = LinkMonitor()
    public var deviceName: String

    /// Asks the user whether to accept an incoming transfer.
    public var consent: (IncomingOffer) async -> ConsentDecision = { _ in .decline(.noAnswer) }
    public var onPeersChanged: (([Peer]) -> Void)?
    public var onLinkChanged: ((LinkSnapshot) -> Void)?
    public var onDiscoveryProblem: ((Discovery.Problem) -> Void)?
    public var onDiscoveryRecovered: (() -> Void)?
    public var onSendPhase: ((SendPhase) -> Void)?
    public var onReceiveStarted: ((ReceiveStart) -> Void)?
    public var onReceiveFinished: ((String, ReceiveOutcome) -> Void)?

    private let configuration: Configuration
    private var discovery: Discovery?
    private let lock = NSLock()
    private var sending = false
    private var receiving = false
    private var sendConnection: Connection?
    private var receiveConnection: Connection?
    private var cancelSendRequested = false
    private var cancelReceiveRequested = false

    public init(configuration: Configuration) throws {
        self.configuration = configuration
        deviceName = configuration.deviceName
        identity = try Identity.loadOrCreate(in: configuration.dataDirectory)
        trustStore = TrustStore(file: configuration.dataDirectory.appendingPathComponent("trusted-peers.json"))
        linkMonitor.interfaceOverride = configuration.interfaceOverride
    }

    public var isSending: Bool { locked { sending } }
    public var isReceiving: Bool { locked { receiving } }
    public var peers: [Peer] { discovery?.peers ?? [] }

    // MARK: Lifecycle

    public func start() throws {
        linkMonitor.handler = { [weak self] snapshot in self?.onLinkChanged?(snapshot) }
        if configuration.linkMonitoring { linkMonitor.start() }

        var settings = Discovery.Configuration(deviceName: deviceName, fingerprint: identity.fingerprint, port: configuration.listenPort)
        settings.restrictToLoopback = configuration.restrictToLoopback
        settings.advertise = configuration.advertise
        settings.directPeers = configuration.directPeers
        let discovery = Discovery(configuration: settings, linkMonitor: linkMonitor)
        discovery.onIncoming = { [weak self] connection in self?.handleIncoming(connection) }
        discovery.onPeersChanged = { [weak self] peers in self?.onPeersChanged?(peers) }
        discovery.onProblem = { [weak self] problem in self?.onDiscoveryProblem?(problem) }
        discovery.onRecovered = { [weak self] in self?.onDiscoveryRecovered?() }
        try discovery.start()
        self.discovery = discovery

        onLinkChanged?(linkMonitor.snapshot)
        if let destination = configuration.defaultDestination {
            ReceiveStateStore(destination: destination).purgeExpired(olderThan: 24 * 60 * 60)
        }
    }

    public func stop() {
        linkMonitor.stop()
        discovery?.stop()
    }

    // MARK: Sending

    public func send(_ manifest: TransferManifest, to peer: Peer, reporter: ProgressTracker, unencrypted: Bool = false) async throws -> Completion {
        guard locked({ () -> Bool in
            let free = !sending
            if free { sending = true }
            cancelSendRequested = false
            return free
        }) else { throw TransferError.busy }
        defer { locked { sending = false; sendConnection = nil } }

        onSendPhase?(.connecting)
        let connection = try await connect(to: peer)
        let cancelledAlready = locked { () -> Bool in
            sendConnection = connection
            return cancelSendRequested
        }
        defer { Task { await connection.close() } }
        if cancelledAlready { throw TransferError.cancelled }

        do {
            // A peer we already trust must present exactly the key we pinned.
            let pinned = peer.fingerprint.flatMap { trustStore.peer(withFingerprint: $0) }
            let (handshake, _) = try await withTimeout(25, onTimeout: Self.closer(connection)) {
                try await Handshake.initiator(connection, identity: self.identity, deviceName: self.deviceName,
                                              expectedPeerKey: pinned?.publicKey, trustStore: self.trustStore)
            }
            try throwIfSendCancelled()
            onSendPhase?(.waitingForAcceptance(code: handshake.pairingCode, peerName: handshake.peer.name))
            let wiredLink = peer.link == .thunderbolt || peer.link == .ethernet || configuration.restrictToLoopback
            let offer = manifest.offer.withUnencrypted(unencrypted && wiredLink)
            try await connection.sendRecord(type: RecordType.message, payload: try Message.offer(offer).encoded())

            // How long to wait is the receiver's user's call; they get two minutes before it counts as no answer.
            let reply = try await withTimeout(180, onTimeout: Self.closer(connection)) { try await Self.receiveMessage(connection) }
            guard case .accepted(let acceptance) = reply else {
                if case .declined(let reason) = reply { throw TransferError.peerDeclined(reason) }
                throw TransferError.protocolError("expected an answer to the offer")
            }

            // They said yes: remember this Mac so next time there's no code to compare.
            trustStore.trust(TrustedPeer(fingerprint: handshake.peer.fingerprint, name: handshake.peer.name,
                                         publicKey: handshake.peer.publicKey))
            try throwIfSendCancelled()
            let streamUnencrypted = offer.wantsUnencrypted && acceptance.isUnencrypted
            if streamUnencrypted { await connection.activatePlaintext() }
            onSendPhase?(.streaming(link: peer.link, unencrypted: streamUnencrypted))
            let sender = Sender(manifest: manifest, connection: connection, acceptance: acceptance, reporter: reporter)
            return try await sender.run()
        } catch {
            if isSendCancelled() { throw TransferError.cancelled }
            throw Self.asTransferError(error)
        }
    }

    /// Tells the other Mac why, then drops the connection so the send loop ends.
    public func cancelSend() {
        let connection = locked { () -> Connection? in
            cancelSendRequested = true
            return sendConnection
        }
        guard let connection else { return }
        Task {
            try? await connection.sendRecord(type: RecordType.message,
                                             payload: try Message.cancel(CancelNotice(reason: .byUser)).encoded())
            // Let the notice reach the other Mac before the line goes down, so its screen
            // can say "stopped there" rather than "connection lost".
            try? await Task.sleep(for: .milliseconds(250))
            await connection.close()
        }
    }

    /// Stops an incoming transfer the user on this Mac no longer wants.
    public func cancelReceiving() {
        let connection = locked { () -> Connection? in
            cancelReceiveRequested = true
            return receiveConnection
        }
        guard let connection else { return }
        Task {
            try? await connection.sendRecord(type: RecordType.message,
                                             payload: try Message.cancel(CancelNotice(reason: .byUser)).encoded())
            // Let the notice reach the other Mac before the line goes down, so its screen
            // can say "stopped there" rather than "connection lost".
            try? await Task.sleep(for: .milliseconds(250))
            await connection.close()
        }
    }

    private func connect(to peer: Peer, timeout: TimeInterval = 15) async throws -> Connection {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        // Keep the traffic on the link the peer was found on: the cable stays the cable.
        if let interface = peer.interface { parameters.requiredInterface = interface }
        let connection = Connection(NWConnection(to: peer.endpoint, using: parameters))
        do {
            try await withTimeout(timeout, onTimeout: Self.closer(connection)) { try await connection.waitUntilReady() }
        } catch {
            await connection.close()
            if error is TimeoutError { throw TransferError.timedOut("a connection to \(peer.name)") }
            if let networkError = error as? NWError { throw TransferError.connectionFailed(networkError.localizedDescription) }
            throw error
        }
        return connection
    }

    private func throwIfSendCancelled() throws {
        if isSendCancelled() { throw TransferError.cancelled }
    }

    /// All state below is guarded by this one lock, always through this helper.
    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func isSendCancelled() -> Bool { locked { cancelSendRequested } }
    private func isReceiveCancelled() -> Bool { locked { cancelReceiveRequested } }

    // MARK: Receiving

    private func handleIncoming(_ nw: NWConnection) {
        Task { await self.runIncoming(nw) }
    }

    private func runIncoming(_ nw: NWConnection) async {
        let connection = Connection(nw)
        do {
            try await withTimeout(30, onTimeout: Self.closer(connection)) { try await connection.waitUntilReady() }
            let (handshake, _) = try await withTimeout(30, onTimeout: Self.closer(connection)) {
                try await Handshake.responder(connection, identity: self.identity, deviceName: self.deviceName,
                                              trustStore: self.trustStore)
            }
            let first = try await withTimeout(60, onTimeout: Self.closer(connection)) { try await Self.receiveMessage(connection) }
            guard case .offer(let offer) = first else { throw TransferError.protocolError("expected an offer") }
            try await runReceive(connection, offer: offer, peer: handshake.peer, pairingCode: handshake.pairingCode)
        } catch {
            await connection.close()
        }
    }

    private func runReceive(_ connection: Connection, offer: Offer, peer: PeerIdentity, pairingCode: String?) async throws {
        let transferID = offer.transferID

        let free = locked { () -> Bool in
            let free = !receiving
            if free {
                receiving = true
                receiveConnection = connection
                cancelReceiveRequested = false
            }
            return free
        }
        guard free else {
            await Self.decline(connection, .busy)
            throw TransferError.busy
        }
        defer { locked { receiving = false; if receiveConnection === connection { receiveConnection = nil } } }

        do {
            try ReceiveSession.validate(offer)
        } catch {
            let problem = Self.asTransferError(error)
            await Self.decline(connection, .invalid)
            onReceiveFinished?(transferID, .failed(problem, canResume: false))
            throw problem
        }

        let decision = await consent(IncomingOffer(transferID: transferID, peer: peer, info: offer.info,
                                                   pairingCode: pairingCode, manifestDigest: offer.manifestDigest,
                                                   items: offer.items, requestsUnencrypted: offer.wantsUnencrypted))
        let reporter = ProgressTracker()
        switch decision {
        case .decline(let reason):
            await Self.decline(connection, reason)
            onReceiveFinished?(transferID, .cancelled)

        case .accept(let destination, let allowUnencrypted):
            let session: ReceiveSession
            do {
                session = try ReceiveSession.accept(offer, from: peer, destination: destination, reporter: reporter)
            } catch {
                let failure = Self.asTransferError(error)
                await Self.decline(connection, .cantWrite)
                onReceiveFinished?(transferID, .failed(failure, canResume: false))
                return
            }

            let wired = await isWiredConnection(connection)
            let streamUnencrypted = offer.wantsUnencrypted && allowUnencrypted && wired
            let acceptance = session.acceptance.withUnencrypted(streamUnencrypted)
            try await connection.sendRecord(type: RecordType.message, payload: try Message.accepted(acceptance).encoded())
            if streamUnencrypted { await connection.activatePlaintext() }
            // The user approved this Mac; from now on its transfers don't need a code.
            trustStore.trust(TrustedPeer(fingerprint: peer.fingerprint, name: peer.name, publicKey: peer.publicKey))

            let alreadyDone = session.state.items.reduce(UInt64(0)) { $0 + ($1.kind == .file ? $1.done : 0) }
            reporter.configure(bytesTotal: offer.info.bytes, itemsTotal: offer.items.count,
                               bytesAlreadyDone: alreadyDone, itemsAlreadyDone: session.acceptance.completed.count)
            onReceiveStarted?(ReceiveStart(transferID: transferID, peer: peer, info: offer.info, reporter: reporter,
                                           isResume: session.isResume, destination: destination, isUnencrypted: streamUnencrypted))

            let outcome = await stream(connection, session: session)
            onReceiveFinished?(transferID, outcome)
        }
    }

    private func stream(_ connection: Connection, session: ReceiveSession) async -> ReceiveOutcome {
        let activity = Activity()
        let watchdog = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if activity.secondsIdle() > 60 {
                    await connection.close()
                    return
                }
            }
        }
        defer { watchdog.cancel() }

        do {
            while true {
                let record = try await connection.receiveRecord()
                activity.touch()
                if record.type == RecordType.fileData {
                    guard record.payload.count >= 12 else { throw TransferError.protocolError("short data frame") }
                    try session.write(item: Int(record.payload.readBE(UInt32.self, at: 0)),
                                      offset: record.payload.readBE(UInt64.self, at: 4),
                                      bytes: record.payload.dropFirst(12))
                    continue
                }
                switch try Message.decode(record.payload) {
                case .begin:
                    break
                case .itemStart(let header):
                    try session.beginItem(header)
                case .itemEnd(let digest):
                    try session.finishItem(digest)
                case .itemFailed(let failure):
                    session.senderFailed(failure)
                case .finish:
                    let completion = session.finalize()
                    try await connection.sendRecord(type: RecordType.message, payload: try Message.complete(completion).encoded())
                    return .completed(completion)
                case .cancel:
                    session.abandon()
                    return .cancelled
                default:
                    throw TransferError.protocolError("unexpected message while receiving")
                }
            }
        } catch {
            let problem = Self.asTransferError(error)
            switch problem {
            case .diskFull, .permissionDenied:
                // Say why, so the sender's screen can explain it. What was received stays for a retry.
                let reason: CancelReason = problem == .diskFull ? .diskFull : .permissionDenied
                try? await connection.sendRecord(type: RecordType.message, payload: try Message.cancel(CancelNotice(reason: reason)).encoded())
                session.interrupt()
                return .failed(problem, canResume: true)

            default:
                if isReceiveCancelled() {
                    // The user here stopped it; cancelReceiving() has already told the sender.
                    session.abandon()
                    return .cancelled
                }
                switch problem {
                case .cancelled, .connectionFailed, .timedOut:
                    // The other Mac went away. Keep what arrived so its next attempt continues.
                    session.interrupt()
                    return .interrupted
                default:
                    session.abandon()
                    return .failed(problem, canResume: false)
                }
            }
        }
    }

    // MARK: Helpers

    private func isWiredConnection(_ connection: Connection) async -> Bool {
        if configuration.restrictToLoopback { return true }
        if let name = await connection.usedInterfaceName(), linkMonitor.isThunderbolt(name) { return true }
        let kind = await connection.usedInterfaceType()
        return kind == .wiredEthernet || kind == .loopback
    }

    /// Says why not, then gives the notice a moment to reach the other Mac before the
    /// line goes down, so its screen can give the reason rather than "connection lost".
    private static func decline(_ connection: Connection, _ reason: DeclineReason) async {
        try? await connection.sendRecord(type: RecordType.message, payload: try Message.declined(reason).encoded())
        try? await Task.sleep(for: .milliseconds(250))
    }

    /// Drops the receive connection without telling the sender, as a cable being
    /// unplugged would. Exposed for tests and diagnostics.
    public func simulateConnectionDrop() {
        guard let connection = locked({ receiveConnection }) else { return }
        Task { await connection.close() }
    }

    private static func receiveMessage(_ connection: Connection) async throws -> Message {
        while true {
            let record = try await connection.receiveRecord()
            if record.type == RecordType.message { return try Message.decode(record.payload) }
        }
    }

    private static func closer(_ connection: Connection) -> @Sendable () async -> Void {
        { await connection.close() }
    }

    /// Folds the lower-level error kinds into the user-facing one.
    static func asTransferError(_ error: Error) -> TransferError {
        switch error {
        case let failure as TransferError:
            return failure
        case let failure as ReceiveSession.Fatal:
            switch failure {
            case .diskFull: return .diskFull
            case .cannotWrite(let name): return .permissionDenied("couldn't save into the \(name) folder")
            }
        case let failure as Connection.Failure:
            return failure == .closedByPeer ? .connectionFailed("The connection to the other Mac was closed.")
                                             : .connectionFailed(failure.localizedDescription)
        case let failure as NWError:
            return .connectionFailed(failure.localizedDescription)
        case is CancellationError:
            return .cancelled
        case is TimeoutError:
            return .timedOut("the other Mac")
        default:
            return .protocolError((error as NSError).localizedDescription)
        }
    }
}

/// Last time something arrived on a connection; lets a watchdog notice a stalled peer.
final class Activity: @unchecked Sendable {
    private let lock = NSLock()
    private var last = uptime()

    func touch() { lock.lock(); last = uptime(); lock.unlock() }
    func secondsIdle() -> TimeInterval { lock.lock(); defer { lock.unlock() }; return uptime() - last }
}
