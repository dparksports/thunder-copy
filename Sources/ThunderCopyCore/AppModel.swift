import Foundation
import Observation

/// Something that needs the person's decision or acknowledgement.
public struct UserAlert: Identifiable, Sendable {
    public struct Action: Identifiable, Sendable {
        public let id = UUID()
        public let title: String
        public let handler: @Sendable () -> Void

        public init(title: String, handler: @escaping @Sendable () -> Void) {
            self.title = title
            self.handler = handler
        }
    }

    public let id = UUID()
    public let title: String
    public let message: String
    public let actions: [Action]

    public init(title: String, message: String = "", actions: [Action] = [Action(title: "OK", handler: {})]) {
        self.title = title
        self.message = message
        self.actions = actions
    }
}

/// One send, from the click on Send to the result on screen.
@MainActor @Observable public final class OutgoingTransfer {
    public enum Stage: Hashable, Sendable {
        case preparing
        case connecting
        case waitingForAcceptance(code: String?, peerName: String)
        case sending(link: LinkKind, unencrypted: Bool)
        case sent
        case failed(TransferProblem)
        case cancelled

        public var isFinished: Bool {
            switch self {
            case .sent, .failed, .cancelled: return true
            default: return false
            }
        }
    }

    public let peer: Peer
    public let urls: [URL]
    public internal(set) var manifest: TransferManifest?
    public internal(set) var stage = Stage.preparing
    public internal(set) var progress = ProgressTracker.Snapshot(bytesDone: 0, bytesTotal: 0, itemsDone: 0, itemsTotal: 0, currentPath: [])
    public internal(set) var bytesPerSecond: Double?
    public internal(set) var secondsRemaining: TimeInterval?
    /// Distinguishes "I stopped this" from "they stopped that".
    public internal(set) var userCancelled = false
    private var estimator = SpeedEstimator()

    init(peer: Peer, urls: [URL]) {
        self.peer = peer
        self.urls = urls
    }

    public var isFinished: Bool { stage.isFinished }
    public var isWaitingForAnswer: Bool { if case .waitingForAcceptance = stage { return true }; return false }

    /// The code to compare, only while the other Mac hasn't been paired with yet.
    public var pairingCode: String? { if case .waitingForAcceptance(let code, _) = stage { return code }; return nil }

    public var failure: TransferProblem? { if case .failed(let problem) = stage { return problem }; return nil }
    public var itemsDescription: String { manifest.map { Format.items($0.info) } ?? "" }

    public var headline: String {
        switch stage {
        case .preparing: return "Getting the files ready…"
        case .connecting: return "Connecting to \(peer.name)…"
        case .waitingForAcceptance: return "Waiting for \(peer.name) to accept…"
        case .sending: return "Sending to \(peer.name)"
        case .sent: return "Sent to \(peer.name)"
        case .failed(let problem): return problem.title
        case .cancelled: return userCancelled ? "Sending cancelled" : "The transfer was stopped on the other Mac."
        }
    }

    func attach(_ manifest: TransferManifest) {
        self.manifest = manifest
        progress.bytesTotal = manifest.info.bytes
        progress.itemsTotal = manifest.info.itemCount
    }

    func apply(_ phase: SendPhase) {
        switch phase {
        case .connecting: stage = .connecting
        case .waitingForAcceptance(let code, let peerName): stage = .waitingForAcceptance(code: code, peerName: peerName)
        case .streaming(let link, let unencrypted):
            stage = .sending(link: link, unencrypted: unencrypted)
            estimator.reset()
        }
    }

    func apply(_ snapshot: ProgressTracker.Snapshot) {
        progress = snapshot
        estimator.record(bytesDone: snapshot.bytesDone)
        bytesPerSecond = estimator.bytesPerSecond
        secondsRemaining = estimator.remaining(bytesDone: snapshot.bytesDone, total: snapshot.bytesTotal)
    }

    func succeed() {
        bytesPerSecond = nil
        secondsRemaining = nil
        progress.bytesDone = progress.bytesTotal
        progress.itemsDone = progress.itemsTotal
        progress.currentPath = []
        bytesPerSecond = nil
        stage = .sent
    }

    func fail(_ error: Error) {
        bytesPerSecond = nil
        secondsRemaining = nil
        if case TransferError.cancelled = error {
            stage = .cancelled
        } else {
            stage = .failed((error as? TransferError ?? .protocolError("unknown")).presentation)
        }
    }
}

/// One incoming transfer, from Accept to the files being in place.
@MainActor @Observable public final class IncomingTransfer: Identifiable {
    public enum Stage: Hashable, Sendable {
        case receiving
        case received
        /// The other Mac went away; its next attempt continues from here.
        case interrupted
        case cancelled(byUser: Bool)
        case failed(TransferProblem, canResume: Bool)

        public var isFinished: Bool {
            switch self {
            case .receiving: return false
            default: return true
            }
        }
    }

    public let id: String
    public let peer: PeerIdentity
    public let info: TransferInfo
    public let destination: URL
    /// This offer continued an earlier, interrupted one.
    public let isResume: Bool
    /// True when both Macs agreed to stream without AES-GCM over a wired link.
    public let isUnencrypted: Bool
    public internal(set) var stage = Stage.receiving
    public internal(set) var progress = ProgressTracker.Snapshot(bytesDone: 0, bytesTotal: 0, itemsDone: 0, itemsTotal: 0, currentPath: [])
    public internal(set) var bytesPerSecond: Double?
    public internal(set) var secondsRemaining: TimeInterval?
    /// Where everything ended up, relative to the destination.
    public internal(set) var savedPaths: [[String]] = []
    var reporter: ProgressTracker?
    var cancelRequested = false
    private var estimator = SpeedEstimator()

    init(id: String, peer: PeerIdentity, info: TransferInfo, destination: URL, isResume: Bool, isUnencrypted: Bool = false) {
        self.id = id
        self.peer = peer
        self.info = info
        self.destination = destination
        self.isResume = isResume
        self.isUnencrypted = isUnencrypted
    }

    public var isFinished: Bool { stage.isFinished }
    public var failure: TransferProblem? { if case .failed(let problem, _) = stage { return problem }; return nil }

    public var headline: String {
        switch stage {
        case .receiving: return "Receiving from \(peer.name)"
        case .received: return "Received from \(peer.name)"
        case .interrupted: return "Transfer interrupted"
        case .cancelled(let byUser): return byUser ? "Receiving cancelled" : "Stopped on the other Mac."
        case .failed(let problem, _): return problem.title
        }
    }

    /// The one thing received, if there was exactly one; otherwise the folder it all went into.
    public var revealURL: URL {
        savedPaths.count == 1 ? savedPaths[0].reduce(destination) { $0.appendingPathComponent($1) } : destination
    }

    func apply(_ snapshot: ProgressTracker.Snapshot) {
        progress = snapshot
        estimator.record(bytesDone: snapshot.bytesDone)
        bytesPerSecond = estimator.bytesPerSecond
        secondsRemaining = estimator.remaining(bytesDone: snapshot.bytesDone, total: snapshot.bytesTotal)
    }

    func settle(_ newStage: Stage) {
        bytesPerSecond = nil
        secondsRemaining = nil
        stage = newStage
    }
}

/// An offer from another Mac, waiting for the person here to answer.
@MainActor @Observable public final class IncomingRequest: Identifiable {
    public let id: String
    public let peer: PeerIdentity
    public let info: TransferInfo
    /// Six digits when this Mac hasn't paired with the sender yet.
    public let pairingCode: String?
    /// What's being offered, by name.
    public let names: [String]
    /// True when the sender asked to skip AES-GCM over a wired link.
    public let requestsUnencrypted: Bool
    public var destination: URL {
        didSet { status = DestinationCheck.evaluate(destination, requiredBytes: info.bytes) }
    }
    public internal(set) var status: DestinationStatus
    var continuation: CheckedContinuation<ConsentDecision, Never>?

    var isPending: Bool { continuation != nil }
    public var canAccept: Bool { status.isReady }

    init(id: String, peer: PeerIdentity, info: TransferInfo, pairingCode: String?, names: [String],
         destination: URL, requestsUnencrypted: Bool = false) {
        self.id = id
        self.peer = peer
        self.info = info
        self.pairingCode = pairingCode
        self.names = names
        self.destination = destination
        self.requestsUnencrypted = requestsUnencrypted
        status = DestinationCheck.evaluate(destination, requiredBytes: info.bytes)
    }
}

/// Everything the window shows, driven by the engine's callbacks. No AppKit here,
/// so the whole flow can be exercised by tests with two coordinators on loopback.
@MainActor @Observable public final class AppModel {
    public struct Configuration {
        public var dataDirectory = AppModel.defaultDataDirectory
        public var defaults: UserDefaults = .standard
        public var listenPort: UInt16?
        public var restrictToLoopback = false
        public var advertise = true
        public var directPeers: [DirectPeer] = []
        public var interfaceOverride: String?
        public var linkMonitoring = true
        public init() {}
    }

    public nonisolated static var defaultDataDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ThunderCopy", isDirectory: true)
    }

    /// How long an unanswered request stays on screen before the sender is told.
    public var requestTimeout: Duration = .seconds(120)

    public let coordinator: Coordinator
    public let settings: SettingsStore

    // The link, and who's on it.
    public private(set) var link = LinkSnapshot()
    public private(set) var peers: [Peer] = []
    public private(set) var problem: Discovery.Problem?
    public private(set) var isListening = false
    public private(set) var trusted: [TrustedPeer] = []

    // What's about to be sent.
    public private(set) var selection: [SelectionItem] = []
    public private(set) var selectionManifest: TransferManifest?
    public private(set) var selectionProblem: String?
    private var selectionBuild: Task<Void, Never>?
    private var dropTarget: Peer?

    // In flight.
    public private(set) var outgoing: OutgoingTransfer?
    public private(set) var incomingRequest: IncomingRequest?
    public private(set) var incoming: IncomingTransfer?
    private var accepted: Set<String> = []
    private var started = false
    private var keepAwake: NSObjectProtocol?

    /// High-level events for platform feedback (notifications, subtle sounds, VoiceOver).
    public enum Event: Sendable {
        case incomingRequest(peerName: String, itemsDescription: String)
        case sent(peerName: String, itemsDescription: String)
        case received(peerName: String, itemsDescription: String, revealURL: URL)
        case failed(title: String)
    }

    public var alert: UserAlert?
    /// Asks the app to bring its window forward (an offer arrived).
    public var onAttentionNeeded: (() -> Void)?
    /// "Show in Finder".
    public var onReveal: ((URL) -> Void)?
    /// Platform feedback hook for sounds, notifications, and accessibility announcements.
    public var onEvent: ((Event) -> Void)?

    public init(configuration: Configuration = Configuration()) throws {
        settings = SettingsStore(defaults: configuration.defaults)
        var engine = Coordinator.Configuration(dataDirectory: configuration.dataDirectory, deviceName: settings.deviceName,
                                               listenPort: configuration.listenPort)
        engine.restrictToLoopback = configuration.restrictToLoopback
        engine.advertise = configuration.advertise
        engine.directPeers = configuration.directPeers
        engine.interfaceOverride = configuration.interfaceOverride
        engine.linkMonitoring = configuration.linkMonitoring
        engine.defaultDestination = settings.destination
        coordinator = try Coordinator(configuration: engine)
        trusted = coordinator.trustStore.all()
        wire()
    }

    // MARK: Derived state

    public var connection: ConnectionPresentation {
        ConnectionPresentation.make(link: link, peers: peers, problem: problem, listening: isListening)
    }

    public var setupSteps: [SetupStep] {
        SetupStep.make(link: link, peers: peers, problem: problem, listening: isListening)
    }

    public var selectionInfo: TransferInfo? { selectionManifest?.info }

    public var canSend: Bool { selectionManifest != nil && outgoing?.isFinished != false && !peers.isEmpty }

    public var isPreparingSelection: Bool { !selection.isEmpty && selectionManifest == nil && selectionProblem == nil }

    /// True while bytes are moving in either direction; the app keeps the Mac awake meanwhile.
    public var hasActiveTransfer: Bool {
        if let outgoing, !outgoing.isFinished { return true }
        if let incoming, !incoming.isFinished { return true }
        return false
    }

    /// Combined completion fraction (0...1) across all active transfers, for the Dock tile and menu bar.
    public var activeTransferProgress: Double? {
        var done: UInt64 = 0
        var total: UInt64 = 0
        var active = false
        if let outgoing, !outgoing.isFinished {
            active = true
            done &+= outgoing.progress.bytesDone
            total &+= outgoing.progress.bytesTotal
        }
        if let incoming, !incoming.isFinished {
            active = true
            done &+= incoming.progress.bytesDone
            total &+= incoming.progress.bytesTotal
        }
        guard active else { return nil }
        guard total > 0 else { return 0 }
        return min(1, Double(done) / Double(total))
    }

    // MARK: Lifecycle

    public func start() {
        guard !started else { return }
        started = true
        if case .listenerFailed = problem { problem = nil }
        watchActivity()
        do {
            try coordinator.start()
            isListening = true
        } catch {
            isListening = false
            problem = .listenerFailed(error.localizedDescription)
        }
    }

    public func stop() {
        started = false
        isListening = false
        coordinator.stop()
        if let activity = keepAwake {
            ProcessInfo.processInfo.endActivity(activity)
            keepAwake = nil
        }
    }

    /// A long transfer shouldn't stop because this Mac dozed off. Re-arms itself
    /// whenever anything a transfer's activity depends on changes.
    private func watchActivity() {
        withObservationTracking {
            _ = hasActiveTransfer
        } onChange: {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshKeepAwake()
                self.watchActivity()
            }
        }
    }

    private func refreshKeepAwake() {
        if hasActiveTransfer, keepAwake == nil {
            keepAwake = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled,
                                                              reason: "A ThunderCopy transfer is in progress")
        } else if !hasActiveTransfer, let activity = keepAwake {
            ProcessInfo.processInfo.endActivity(activity)
            keepAwake = nil
        }
    }

    /// A new name only shows up to other Macs once the advertisement is rebuilt.
    private func restart() {
        stop()
        start()
    }

    private func wire() {
        coordinator.consent = { [weak self] offer in
            guard let self else { return .decline(.busy) }
            return await self.decide(on: offer)
        }
        coordinator.onPeersChanged = { [weak self] peers in Task { @MainActor in self?.peers = peers } }
        coordinator.onLinkChanged = { [weak self] snapshot in Task { @MainActor in self?.link = snapshot } }
        coordinator.onDiscoveryProblem = { [weak self] problem in Task { @MainActor in self?.problem = problem } }
        coordinator.onDiscoveryRecovered = { [weak self] in Task { @MainActor in self?.problem = nil } }
        coordinator.onSendPhase = { [weak self] phase in Task { @MainActor in self?.outgoing?.apply(phase) } }
        coordinator.onReceiveStarted = { [weak self] start in Task { @MainActor in self?.receiveStarted(start) } }
        coordinator.onReceiveFinished = { [weak self] id, outcome in Task { @MainActor in self?.receiveFinished(id, outcome) } }
    }

    // MARK: Receiving

    private func decide(on offer: IncomingOffer) async -> ConsentDecision {
        if coordinator.trustStore.isTrusted(offer.peer.fingerprint),
           settings.acceptsFromTrustedAutomatically, settings.destinationIsAvailable {
            accepted.insert(offer.transferID)
            return .accept(destination: settings.destination, allowUnencrypted: settings.unencryptedOnWired)
        }

        let request = IncomingRequest(id: offer.transferID, peer: offer.peer, info: offer.info, pairingCode: offer.pairingCode,
                                      names: offer.topLevelNames, destination: settings.destination,
                                      requestsUnencrypted: offer.requestsUnencrypted)
        incomingRequest = request
        onAttentionNeeded?()
        onEvent?(.incomingRequest(peerName: offer.peer.name, itemsDescription: Format.items(offer.info)))

        // The sender waits three minutes; answer at two rather than let the line drop.
        let limit = requestTimeout
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: limit)
            self?.settle(id: offer.transferID, with: .decline(.noAnswer))
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { continuation in
            request.continuation = continuation
        }
    }

    private func settle(id: String, with decision: ConsentDecision) {
        guard let request = incomingRequest, request.id == id, let continuation = request.continuation else { return }
        request.continuation = nil
        incomingRequest = nil
        continuation.resume(returning: decision)
    }

    public func acceptIncoming() {
        guard let request = incomingRequest, request.canAccept else { return }
        accepted.insert(request.id)
        settle(id: request.id, with: .accept(destination: request.destination, allowUnencrypted: settings.unencryptedOnWired))
    }

    /// For a request sheet the system took down without an answer.
    public func closeIncomingRequest() {
        guard let request = incomingRequest else { return }
        settle(id: request.id, with: .decline(.byUser))
    }

    public func declineIncoming() {
        guard let request = incomingRequest else { return }
        settle(id: request.id, with: .decline(.byUser))
    }

    public func changeIncomingDestination(to url: URL) {
        incomingRequest?.destination = url
        settings.destination = url
    }

    private func receiveStarted(_ start: ReceiveStart) {
        let transfer = IncomingTransfer(id: start.transferID, peer: start.peer, info: start.info,
                                        destination: start.destination, isResume: start.isResume,
                                        isUnencrypted: start.isUnencrypted)
        start.reporter.observe { [weak transfer] snapshot in Task { @MainActor in transfer?.apply(snapshot) } }
        // configure() emitted before anyone was listening, so the first count has to be read by hand.
        transfer.apply(start.reporter.latest)
        incoming = transfer
    }

    private func receiveFinished(_ id: String, _ outcome: ReceiveOutcome) {
        defer { reloadTrusted() }
        switch outcome {
        case .completed(let completion):
            guard let transfer = incoming, transfer.id == id else { return }
            transfer.apply(transfer.reporter?.latest ?? transfer.progress)
            transfer.savedPaths = completion.results.compactMap { if case .saved(let path) = $0.outcome { return path } else { return nil } }
            transfer.settle(.received)
            onEvent?(.received(peerName: transfer.peer.name, itemsDescription: Format.items(transfer.info), revealURL: transfer.revealURL))
        case .interrupted:
            if let transfer = incoming, transfer.id == id {
                transfer.settle(.interrupted)
                onEvent?(.failed(title: transfer.headline))
            }
        case .cancelled:
            if let transfer = incoming, transfer.id == id { transfer.settle(.cancelled(byUser: transfer.cancelRequested)) }
        case .failed(let error, let canResume):
            guard accepted.contains(id) else { return }   // refused before anyone was asked; nothing to show
            if let transfer = incoming, transfer.id == id {
                transfer.settle(.failed(error.presentation, canResume: canResume))
                onEvent?(.failed(title: error.presentation.title))
            } else {
                alert = UserAlert(title: "The files couldn't be saved.", message: error.presentation.explanation)
                onEvent?(.failed(title: "The files couldn't be saved."))
            }
        }
    }

    public func cancelReceiving() {
        incoming?.cancelRequested = true
        coordinator.cancelReceiving()
    }

    /// "The same Mac can try again" is their move; this just clears the card.
    public func dismissIncoming() {
        guard incoming?.isFinished == true else { return }
        incoming = nil
    }

    // MARK: Sending

    public func addSelection(_ urls: [URL]) {
        let known = Set(selection.map { $0.url.standardizedFileURL.path })
        var items = selection
        for url in urls where !known.contains(url.standardizedFileURL.path) { items.append(SelectionItem(url: url)) }
        guard items.count != selection.count else { return }
        selection = items
        rebuildSelection()
    }

    public func removeSelection(_ item: SelectionItem) {
        selection.removeAll { $0.id == item.id }
        rebuildSelection()
    }

    public func clearSelection() {
        guard !selection.isEmpty else { return }
        selection = []
        rebuildSelection()
    }

    /// Files dropped straight onto a Mac in the list go without a second click.
    public func drop(_ urls: [URL], on peer: Peer) {
        guard outgoing?.isFinished != false else { return }
        addSelection(urls)
        dropTarget = peer
        sendWhenReady()
    }

    private func rebuildSelection() {
        selectionBuild?.cancel()
        selectionManifest = nil
        selectionProblem = nil
        dropTarget = nil
        let urls = selection.map(\.url)
        guard !urls.isEmpty else { return }
        selectionBuild = Task {
            let result = await Task.detached(priority: .userInitiated) { try ManifestBuilder.build(urls) }.result
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let manifest):
                selectionManifest = manifest
                sendWhenReady()
            case .failure(let error):
                if let failure = error as? TransferError, case .unreadable(let name) = failure {
                    selectionProblem = "\(name) couldn't be read. Remove it from the list to send the rest."
                } else {
                    selectionProblem = "These items couldn't be read."
                }
            }
        }
    }

    private func sendWhenReady() {
        guard let target = dropTarget, let manifest = selectionManifest else { return }
        dropTarget = nil
        beginSend(of: manifest, urls: selection.map(\.url), to: target)
    }

    public func send(to peer: Peer) {
        guard outgoing?.isFinished != false else { return }
        if let selectionProblem {
            alert = UserAlert(title: "These items can't be sent.", message: selectionProblem)
            return
        }
        guard let manifest = selectionManifest else { return }
        beginSend(of: manifest, urls: selection.map(\.url), to: peer)
    }

    /// Trying again reuses the manifest, so the other Mac continues instead of starting over.
    public func retrySend() {
        guard let previous = outgoing, let manifest = previous.manifest, previous.isFinished else { return }
        let peer = peers.first { $0.id == previous.peer.id } ?? previous.peer
        outgoing = nil
        beginSend(of: manifest, urls: previous.urls, to: peer)
    }

    private func beginSend(of manifest: TransferManifest, urls: [URL], to peer: Peer) {
        let transfer = OutgoingTransfer(peer: peer, urls: urls)
        outgoing = transfer
        let reporter = ProgressTracker()
        reporter.observe { [weak transfer] snapshot in Task { @MainActor in transfer?.apply(snapshot) } }
        let unencrypted = settings.unencryptedOnWired
        Task {
            transfer.attach(manifest)
            do {
                _ = try await coordinator.send(manifest, to: peer, reporter: reporter, unencrypted: unencrypted)
                transfer.apply(reporter.latest)
                transfer.succeed()
                onEvent?(.sent(peerName: peer.name, itemsDescription: transfer.itemsDescription))
            } catch {
                transfer.fail(error)
                if case .failed(let problem) = transfer.stage {
                    onEvent?(.failed(title: problem.title))
                }
            }
            reloadTrusted()
        }
    }

    public func cancelSending() {
        outgoing?.userCancelled = true
        coordinator.cancelSend()
    }

    /// Clears a finished card.
    public func dismissOutgoing() {
        guard outgoing?.isFinished == true else { return }
        outgoing = nil
    }

    // MARK: Settings

    public func setDeviceName(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != settings.deviceName else { return }
        settings.deviceName = trimmed
        coordinator.deviceName = trimmed
        restart()
    }

    public func setDestination(_ url: URL) {
        settings.destination = url
        incomingRequest?.destination = url
    }

    public func setAcceptsFromTrustedAutomatically(_ enabled: Bool) {
        settings.acceptsFromTrustedAutomatically = enabled
    }

    public func setPlaysSounds(_ enabled: Bool) {
        settings.playsSounds = enabled
    }

    public func setUnencryptedOnWired(_ enabled: Bool) {
        settings.unencryptedOnWired = enabled
    }

    public func forget(_ peer: TrustedPeer) {
        coordinator.trustStore.forget(fingerprint: peer.fingerprint)
        reloadTrusted()
    }

    private func reloadTrusted() {
        trusted = coordinator.trustStore.all()
    }
}

#if DEBUG
extension OutgoingTransfer {
    public func debugMarkCancelledByUser() { userCancelled = true }
}

extension AppModel {
    /// Puts a state on screen without any networking, for render checks of the real views.
    public func debugShow(link: LinkSnapshot = LinkSnapshot(), peers: [Peer] = [], problem: Discovery.Problem? = nil,
                          listening: Bool = true) {
        self.link = link
        self.peers = peers
        self.problem = problem
        isListening = listening
    }

    public func debugShow(selection: [SelectionItem] = [], manifest: TransferManifest? = nil, problem: String? = nil) {
        self.selection = selection
        selectionManifest = manifest
        selectionProblem = problem
    }

    public func debugReloadTrusted() { reloadTrusted() }

    /// Makes start() a no-op, so a rendered window can't switch a fixture on for real.
    public func debugMarkStarted() {
        started = true
        isListening = true
    }
    public func debugShow(outgoing: OutgoingTransfer?) { self.outgoing = outgoing }
    public func debugShow(incoming: IncomingTransfer?) { self.incoming = incoming }
    public func debugShow(request: IncomingRequest?) { incomingRequest = request }

    public func debugMakeOutgoing(peer: Peer, stage: OutgoingTransfer.Stage, info: TransferInfo = TransferInfo(files: 128, folders: 3, bytes: 3_400_000_000),
                                  bytesDone: UInt64 = 1_200_000_000) -> OutgoingTransfer {
        let transfer = OutgoingTransfer(peer: peer, urls: [])
        transfer.attach(dummyManifest(info))
        transfer.progress.bytesDone = bytesDone
        transfer.progress.itemsDone = 46
        transfer.progress.currentPath = ["Photos", "2024", "IMG_0412.jpg"]
        transfer.bytesPerSecond = 812_000_000
        transfer.secondsRemaining = Double(max(0, info.bytes - bytesDone)) / 812_000_000
        if case .sending(_, let unencrypted) = stage { transfer.stage = .sending(link: peer.link, unencrypted: unencrypted) } else { transfer.stage = stage }
        return transfer
    }

    public func debugMakeIncoming(peer: PeerIdentity, stage: IncomingTransfer.Stage, info: TransferInfo = TransferInfo(files: 128, folders: 3, bytes: 3_400_000_000),
                                  bytesDone: UInt64 = 1_200_000_000) -> IncomingTransfer {
        let transfer = IncomingTransfer(id: UUID().uuidString, peer: peer, info: info,
                                        destination: SettingsStore.preferredDefault(), isResume: false)
        transfer.progress = ProgressTracker.Snapshot(bytesDone: bytesDone, bytesTotal: info.bytes, itemsDone: 46,
                                                     itemsTotal: info.itemCount, currentPath: ["Photos", "2024", "IMG_0412.jpg"])
        transfer.bytesPerSecond = 812_000_000
        transfer.secondsRemaining = Double(max(0, info.bytes - bytesDone)) / 812_000_000
        if case .receiving = stage {} else { transfer.stage = stage }
        return transfer
    }

    public func debugMakeRequest(peer: PeerIdentity, names: [String] = ["Photos", "Notes.txt"], code: String? = "294816",
                                 info: TransferInfo = TransferInfo(files: 128, folders: 1, bytes: 3_400_000_000),
                                 destination: URL = SettingsStore.preferredDefault()) -> IncomingRequest {
        IncomingRequest(id: UUID().uuidString, peer: peer, info: info, pairingCode: code, names: names, destination: destination)
    }

    func dummyManifest(_ info: TransferInfo) -> TransferManifest {
        TransferManifest(transferID: UUID().uuidString, items: [], sources: [:], info: info, digest: randomBytes(32))
    }
}
#endif
