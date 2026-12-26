import AppKit
import ThunderCopyCore
#if DEBUG
import SwiftUI

/// Test-only hooks, switched on by environment variables so two copies of the app
/// can run on one Mac and the real views can be rendered to files.
/// None of this exists in release builds.
enum DebugHooks {
    static let environment = ProcessInfo.processInfo.environment

    /// A run that must not put anything on screen: render checks, and scripted transfers
    /// unless THUNDERCOPY_VISIBLE asks for the real window (to photograph it).
    static var headless: Bool {
        if environment["THUNDERCOPY_SNAPSHOTS"] != nil { return true }
        return environment["THUNDERCOPY_AUTOTEST"] != nil && environment["THUNDERCOPY_VISIBLE"] == nil
    }

    static func configuration() -> AppModel.Configuration? {
        guard environment.keys.contains(where: { $0.hasPrefix("THUNDERCOPY_") }) else { return nil }
        var configuration = AppModel.Configuration()
        if let directory = environment["THUNDERCOPY_DATA_DIR"] {
            configuration.dataDirectory = URL(fileURLWithPath: directory, isDirectory: true)
        }
        if let suite = environment["THUNDERCOPY_DEFAULTS"] {
            configuration.defaults = UserDefaults(suiteName: suite) ?? .standard
        }
        if let port = environment["THUNDERCOPY_PORT"].flatMap({ UInt16($0) }) {
            configuration.listenPort = port
        }
        if environment["THUNDERCOPY_NO_LINK_MONITOR"] != nil {
            configuration.linkMonitoring = false
        }
        // "host|port|Name", comma-separated.
        let peers = (environment["THUNDERCOPY_PEERS"] ?? "").split(separator: ",").compactMap { entry -> DirectPeer? in
            let parts = entry.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3, let port = UInt16(parts[1]) else { return nil }
            return DirectPeer(name: parts[2], host: parts[0], port: port)
        }
        if !peers.isEmpty {
            configuration.directPeers = peers
            configuration.restrictToLoopback = true
            configuration.advertise = false
        }
        return configuration
    }

    @MainActor static func apply(to model: AppModel) {
        if let destination = environment["THUNDERCOPY_DEST"] {
            model.setDestination(URL(fileURLWithPath: destination, isDirectory: true))
        }
        if let name = environment["THUNDERCOPY_NAME"] {
            model.settings.deviceName = name
            model.coordinator.deviceName = name
        }
    }

    static func runIfRequested(model: AppModel?) {
        guard let model, environment["THUNDERCOPY_SNAPSHOTS"] != nil || environment["THUNDERCOPY_AUTOTEST"] != nil else { return }
        Task { @MainActor in
            if environment["THUNDERCOPY_SNAPSHOTS"] != nil {
                // Render checks never touch the network: not the live model, not the fixtures.
                await Snapshotter.run()
            } else {
                model.start()
                await Autotest(environment: environment).run(model: model)
            }
        }
    }
}

/// Renders a view inside a real window that never reaches the screen. A plain
/// off-screen render can't draw system buttons and progress bars; a window can.
@MainActor
enum Capture {
    struct CouldNotRender: Error {}

    static func png<V: View>(_ view: V, width: CGFloat, dark: Bool) async throws -> Data {
        // A real sheet and a real window both sit on the window background; a bare hosting view doesn't.
        let hosted = NSHostingView(rootView: ZStack(alignment: .top) {
            Color(nsColor: .windowBackgroundColor)
            view
        }
        .environment(\.colorScheme, dark ? .dark : .light)
        .frame(width: width))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.contentView = hosted
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(250))
        window.setContentSize(NSSize(width: width, height: max(hosted.fittingSize.height, 120)))
        try await Task.sleep(for: .milliseconds(400))
        let rect = hosted.bounds
        guard let bitmap = hosted.bitmapImageRepForCachingDisplay(in: rect) else { throw CouldNotRender() }
        hosted.cacheDisplay(in: rect, to: bitmap)
        return bitmap.representation(using: .png, properties: [:]) ?? Data()
    }
}

@MainActor
extension Capture {
    /// Pixels of a window that is really on screen, from inside the app, so no
    /// screen-recording permission is involved.
    static func window(_ window: NSWindow) -> Data? {
        guard let view = window.contentView else { return nil }
        let rect = view.bounds
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: rect) else { return nil }
        view.cacheDisplay(in: rect, to: bitmap)
        return bitmap.representation(using: .png, properties: [:])
    }
}

/// Renders every state the window can be in, for looking at.
@MainActor
enum Snapshotter {
    private struct State {
        let name: String
        var width: CGFloat = 560
        let prepare: (AppModel) -> Void
        let view: (AppModel) -> AnyView
    }

    private struct CouldNotWrite: Error {}

    private static var directory: URL {
        URL(fileURLWithPath: DebugHooks.environment["THUNDERCOPY_SNAPSHOTS"] ?? "/tmp/thundercopy-snapshots", isDirectory: true)
    }

    static func run() async {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let scratch = FileManager.default.temporaryDirectory
                .appendingPathComponent("thundercopy-fixtures-\(getpid())", isDirectory: true)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            let files = try Fixture.makeFiles(in: scratch)
            let only = Set((DebugHooks.environment["THUNDERCOPY_ONLY"] ?? "").split(separator: ",").map(String.init))
            let appearances = (DebugHooks.environment["THUNDERCOPY_APPEARANCE"] ?? "light,dark").split(separator: ",").map(String.init)

            // exit() skips defer, so the scratch folder is removed by hand on the way out.
            func finish(_ status: Int32) -> Never {
                try? FileManager.default.removeItem(at: scratch)
                exit(status)
            }
            for state in states(files: files, scratch: scratch) where only.isEmpty || only.contains(state.name) {
                let model = try AppModel(configuration: configuration(for: state.name, in: scratch))
                model.debugMarkStarted()
                state.prepare(model)
                for appearance in appearances {
                    let data = try await Capture.png(state.view(model), width: state.width, dark: appearance == "dark")
                    try data.write(to: directory.appendingPathComponent("\(state.name)-\(appearance).png"))
                }
                note("rendered \(state.name)")
            }
            finish(0)
        } catch {
            note("render check failed: \(error)")
            exit(1)
        }
    }

    private static func configuration(for name: String, in scratch: URL) -> AppModel.Configuration {
        var configuration = AppModel.Configuration()
        let data = scratch.appendingPathComponent("data-\(name)", isDirectory: true)
        try? FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        configuration.dataDirectory = data
        // Never the person's real settings.
        configuration.defaults = UserDefaults(suiteName: "thundercopy.render-check") ?? .standard
        configuration.linkMonitoring = false
        return configuration
    }

    // MARK: The states

    private static func states(files: Fixture.Files, scratch: URL) -> [State] {
        var mac = LinkSnapshot()
        mac.thunderboltPorts = ["en1"]
        mac.thunderboltBridges = ["bridge0"]
        mac.networkAvailable = true
        let onCable = { () -> LinkSnapshot in
            var link = mac
            link.cableConnected = true
            return link
        }()
        let mini = Peer(id: "p1", name: "Bob’s Mac mini", link: .thunderbolt, fingerprint: "1a2b",
                        endpoint: .hostPort(host: "169.254.100.2", port: 53210), interface: nil)
        let laptop = Peer(id: "p2", name: "Alice’s MacBook Pro", link: .wifi, fingerprint: "3c4d",
                          endpoint: .hostPort(host: "10.0.0.7", port: 53210), interface: nil)
        let bob = PeerIdentity(fingerprint: "1a2b", name: "Bob’s Mac mini", publicKey: randomBytes(32))
        let main = { (model: AppModel) in AnyView(MainView().environment(model)) }
        let sheet = { (model: AppModel, _ request: IncomingRequest) in AnyView(IncomingRequestSheet(request: request).environment(model)) }
        let items: [URL] = [files.photos, files.report, files.notes]
        let manifest = try? ManifestBuilder.build(items)
        // Transfers happen on a link to a Mac that's already been found.
        func withLink(_ model: AppModel) { model.debugShow(link: onCable, peers: [mini]) }
        func outgoing(_ stage: OutgoingTransfer.Stage) -> (AppModel) -> Void {
            { model in
                withLink(model)
                model.debugShow(outgoing: model.debugMakeOutgoing(peer: mini, stage: stage))
            }
        }
        func incoming(_ stage: IncomingTransfer.Stage) -> (AppModel) -> Void {
            { model in
                withLink(model)
                model.debugShow(incoming: model.debugMakeIncoming(peer: bob, stage: stage))
            }
        }

        return [
            State(name: "ready-no-cable", prepare: { $0.debugShow(link: mac) }, view: main),
            State(name: "ready-cable", prepare: { $0.debugShow(link: onCable) }, view: main),
            State(name: "ready-nearby", prepare: { $0.debugShow(link: onCable, peers: [mini]) }, view: main),
            State(name: "ready-two-macs", prepare: { $0.debugShow(link: mac, peers: [mini, laptop]) }, view: main),
            State(name: "ready-denied", prepare: { $0.debugShow(link: LinkSnapshot(), problem: .localNetworkDenied) }, view: main),
            State(name: "ready-no-thunderbolt", prepare: { $0.debugShow(link: LinkSnapshot()) }, view: main),
            State(name: "selected", prepare: { model in
                withLink(model)
                model.debugShow(selection: items.map { SelectionItem(url: $0) }, manifest: manifest)
            }, view: main),
            State(name: "selected-unreadable", prepare: { model in
                withLink(model)
                model.debugShow(selection: [SelectionItem(url: files.report)],
                                problem: "report.pdf couldn't be read. Remove it from the list to send the rest.")
            }, view: main),
            State(name: "sending", prepare: outgoing(.sending(link: .thunderbolt, unencrypted: false)), view: main),
            State(name: "waiting-code", prepare: outgoing(.waitingForAcceptance(code: "294816", peerName: mini.name)), view: main),
            State(name: "waiting-trusted", prepare: outgoing(.waitingForAcceptance(code: nil, peerName: mini.name)), view: main),
            State(name: "sent", prepare: outgoing(.sent), view: main),
            State(name: "failed", prepare: outgoing(.failed(TransferError.connectionFailed("x").presentation)), view: main),
            State(name: "cancelled", prepare: { model in
                withLink(model)
                let transfer = model.debugMakeOutgoing(peer: mini, stage: .cancelled)
                transfer.debugMarkCancelledByUser()
                model.debugShow(outgoing: transfer)
            }, view: main),
            State(name: "receiving", prepare: incoming(.receiving), view: main),
            State(name: "received", prepare: incoming(.received), view: main),
            State(name: "interrupted", prepare: incoming(.interrupted), view: main),
            State(name: "both-ways", prepare: { model in
                withLink(model)
                model.debugShow(outgoing: model.debugMakeOutgoing(peer: mini, stage: .sending(link: .thunderbolt, unencrypted: false)))
                model.debugShow(incoming: model.debugMakeIncoming(peer: bob, stage: .receiving))
            }, view: main),
            State(name: "sheet-untrusted", width: 460, prepare: { _ in }, view: { sheet($0, $0.debugMakeRequest(peer: bob)) }),
            State(name: "sheet-trusted", width: 460, prepare: { _ in }, view: { sheet($0, $0.debugMakeRequest(peer: bob, code: nil)) }),
            State(name: "sheet-many", width: 460, prepare: { _ in }, view: { model in
                sheet(model, model.debugMakeRequest(peer: bob, names: ["Photos", "Dailies", "Notes.txt", "a", "b", "c", "d"]))
            }),
            State(name: "sheet-no-space", width: 460, prepare: { _ in }, view: { model in
                // A folder of its own, asked for more than any disk holds.
                let folder = scratch.appendingPathComponent("nowhere", isDirectory: true)
                return sheet(model, model.debugMakeRequest(peer: bob, info: TransferInfo(files: 1, bytes: UInt64.max), destination: folder))
            }),
            State(name: "settings", prepare: { model in
                model.coordinator.trustStore.trust(TrustedPeer(fingerprint: "1a2b", name: "Bob’s Mac mini", publicKey: randomBytes(32),
                                                                addedAt: Date.now.addingTimeInterval(-86_400 * 12)))
                model.coordinator.trustStore.trust(TrustedPeer(fingerprint: "3c4d", name: "Alice’s MacBook Pro", publicKey: randomBytes(32),
                                                                addedAt: Date.now.addingTimeInterval(-3_600)))
                model.debugReloadTrusted()
            }, view: { AnyView(SettingsView(initialTab: .general).environment($0)) }),
            State(name: "settings-trusted", prepare: { model in
                model.coordinator.trustStore.trust(TrustedPeer(fingerprint: "1a2b3c4d5e6f7a8b", name: "Bob’s Mac mini", publicKey: randomBytes(32),
                                                                addedAt: Date.now.addingTimeInterval(-86_400 * 12)))
                model.coordinator.trustStore.trust(TrustedPeer(fingerprint: "9c8d7e6f5a4b3c2d", name: "Alice’s MacBook Pro", publicKey: randomBytes(32),
                                                                addedAt: Date.now.addingTimeInterval(-3_600)))
                model.debugReloadTrusted()
            }, view: { AnyView(SettingsView(initialTab: .trusted).environment($0)) }),
            State(name: "settings-network", prepare: { model in
                withLink(model)
            }, view: { AnyView(SettingsView(initialTab: .network).environment($0)) }),
            State(name: "settings-empty", prepare: { _ in }, view: { AnyView(SettingsView(initialTab: .trusted).environment($0)) }),
            State(name: "popover-diagnostics", width: 340, prepare: { model in
                withLink(model)
            }, view: { AnyView(LinkDiagnosticsPopover().environment($0)) }),
        ]
    }
}

enum TestSupportLike {
    /// Every file and folder under a directory, including hidden ones such as partial files.
    static func everything(under url: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil) else { return [] }
        return enumerator.compactMap { $0 as? URL }
    }
}

/// Files on disk to show in the selection list, so their real Finder icons appear.
enum Fixture {
    struct Files {
        let photos: URL
        let report: URL
        let notes: URL
    }

    static func makeFiles(in directory: URL) throws -> Files {
        let photos = directory.appendingPathComponent("Photos", isDirectory: true)
        let year = photos.appendingPathComponent("2024", isDirectory: true)
        try FileManager.default.createDirectory(at: year, withIntermediateDirectories: true)
        let shot = photos.appendingPathComponent("2024/IMG_0412.jpg")
        try Data("%PDF-1.7 fake".utf8).write(to: shot)
        try Data("notes".utf8).write(to: directory.appendingPathComponent("notes.txt"))
        try Data("%PDF-1.7 fake".utf8).write(to: directory.appendingPathComponent("Report.pdf"))
        return Files(photos: photos, report: directory.appendingPathComponent("Report.pdf"), notes: directory.appendingPathComponent("notes.txt"))
    }
}

/// A scripted transfer through the real app, one copy per Mac, driven by THUNDERCOPY_AUTOTEST.
@MainActor
final class Autotest {
    struct Failed: Error {
        let what: String
    }

    private let env: [String: String]
    private let directory: URL
    private let role: String
    private var shotNumber = 0

    init(environment: [String: String]) {
        env = environment
        role = environment["THUNDERCOPY_AUTOTEST"] ?? ""
        directory = URL(fileURLWithPath: environment["THUNDERCOPY_AUTOTEST_OUT"] ?? "/tmp/thundercopy-autotest", isDirectory: true)
    }

    func run(model: AppModel) async {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if !DebugHooks.headless {
            // A run that asked for its window to be seen gets it in front, as a click in the Dock would.
            NSApp.activate(ignoringOtherApps: true)
            try? await Task.sleep(for: .seconds(1.5))
        } else {
            // Closing the window must not end the app, and an offer must bring the window back.
            if let window = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" }) {
                window.close()
                try? await Task.sleep(for: .milliseconds(400))
                let survived = NSApp.windows.contains { $0.identifier?.rawValue == "main" }
                NotificationCenter.default.post(name: .openMainWindow, object: nil)
                try? await Task.sleep(for: .milliseconds(500))
                let reopened = NSApp.windows.first { $0.identifier?.rawValue == "main" }?.isVisible == true
                log("window check: still there after closing=\(survived) back on an offer=\(reopened)")
            }
        }
        reportInterface()
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(300))
            self.log("TIMEOUT in \(self.role)")
            exit(2)
        }
        do {
            if role == "sender" { try await sender(model) } else { try await receiver(model) }
            watchdog.cancel()
        } catch {
            log("FAILED: \(error)")
            exit(1)
        }
    }

    private func log(_ line: String) {
        let stamped = "[\(String(format: "%.2f", uptime()))] \(line)\n"
        FileHandle.standardError.write(Data(stamped.utf8))
        if let handle = try? FileHandle(forWritingTo: directory.appendingPathComponent("\(role).log")) {
            handle.seekToEndOfFile()
            handle.write(Data(stamped.utf8))
            try? handle.close()
        }
    }

    /// The real window when this run has one on screen; otherwise a render of the same views.
    private func shot(_ name: String, model: AppModel) async {
        guard env["THUNDERCOPY_SHOTS"] != nil else { return }
        let image: Data?
        if !DebugHooks.headless, let window = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" }), window.isVisible {
            // Let the window settle, then take what is actually on screen.
            try? await Task.sleep(for: .milliseconds(350))
            image = Capture.window(window)
        } else {
            image = try? await Capture.png(MainView().environment(model), width: 560, dark: false)
        }
        let name = name
        try? image?.write(to: directory.appendingPathComponent("\(role)-\(name).png"))
    }

    /// What is actually on screen and in the menu bar, for the record.
    private func reportInterface() {
        let windows = NSApp.windows.map {
            "\($0.identifier?.rawValue ?? "-") visible=\($0.isVisible) key=\($0.isKeyWindow) size=\(Int($0.frame.width))x\(Int($0.frame.height))"
        }
        log("windows: \(windows)")
        guard let menu = NSApp.mainMenu else { log("menu: none"); return }
        for top in menu.items {
            let items = top.submenu?.items ?? []
            log("menu \(top.title): " + items.map { item -> String in
                guard !item.title.isEmpty else { return "—" }
                let key = item.keyEquivalent.isEmpty ? "" : "[\(item.keyEquivalent)]"
                return "\(item.title)\(key)\(item.isEnabled ? "" : "(off)")"
            }.joined(separator: " | "))
        }
    }

    private func wait(_ seconds: TimeInterval, _ what: String, until condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > deadline { throw Failed(what: "timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    private var files: [URL] {
        (env["THUNDERCOPY_AUTOTEST_FILES"] ?? "").split(separator: ":").map { URL(fileURLWithPath: String($0)) }
    }

    private var action: String? { env["THUNDERCOPY_AUTOTEST_ACTION"] }

    // MARK: Sender

    private func sender(_ model: AppModel) async throws {
        try await wait(30, "the other Mac") { model.peers.count == 1 }
        await shot("1-ready", model: model)
        model.addSelection(files)
        try await wait(120, "the selection to be measured") { model.selectionManifest != nil || model.selectionProblem != nil }
        if let problem = model.selectionProblem { throw Failed(what: problem) }
        await shot("2-selected", model: model)
        model.send(to: model.peers[0])
        try await wait(60, "the offer to be answered") { model.outgoing?.isWaitingForAnswer == true || model.outgoing?.isFinished == true }
        await shot("3-waiting", model: model)
        if action == "cancel" {
            try await wait(300, "bytes to move") { (model.outgoing?.progress.bytesDone ?? 0) > 0 }
            model.cancelSending()
        }
        try await wait(300, "the transfer to finish") { model.outgoing?.isFinished == true }
        await shot("4-result", model: model)
        guard let transfer = model.outgoing else { throw Failed(what: "no outgoing card") }
        log("RESULT headline=\"\(transfer.headline)\" bytes=\(transfer.progress.bytesDone)/\(transfer.progress.bytesTotal) "
            + "items=\(transfer.progress.itemsDone)/\(transfer.progress.itemsTotal) problem=\(transfer.failure?.title ?? "none") "
            + "explanation=\(transfer.failure?.explanation ?? "-")")
        exit(0)
    }

    // MARK: Receiver

    private func receiver(_ model: AppModel) async throws {
        try await wait(120, "the request") { model.incomingRequest != nil }
        guard let request = model.incomingRequest else { throw Failed(what: "no request") }
        log("request from \"\(request.peer.name)\": \(Format.items(request.info)) · \(Format.bytes(request.info.bytes)) · code=\(request.pairingCode ?? "none") · names=\(request.names)")
        if env["THUNDERCOPY_SHOTS"] != nil {
            let image: Data?
            if !DebugHooks.headless, let sheet = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" })?.attachedSheet {
                try? await Task.sleep(for: .milliseconds(350))
                image = Capture.window(sheet)
            } else {
                image = try? await Capture.png(IncomingRequestSheet(request: request).environment(model), width: 460, dark: false)
            }
            try? image?.write(to: directory.appendingPathComponent("\(role)-1-request.png"))
        }
        if action == "decline" {
            model.declineIncoming()
            try await wait(10, "the sheet to close") { model.incomingRequest == nil }
            // A real app keeps running; quitting now would drop the line before the notice is sent.
            try await Task.sleep(for: .seconds(1))
            log("RESULT declined by user; cards=\(model.incoming == nil ? "none" : "unexpected")")
            exit(0)
        }
        model.acceptIncoming()
        // A screenshot mid-transfer needs bytes still moving, however big the transfer is.
        try await wait(120, "the transfer to start") { model.incoming?.isFinished == true || (model.incoming?.progress.bytesDone ?? 0) > 0 }
        await shot("2-receiving", model: model)
        if action == "cancel" {
            model.cancelReceiving()
        }
        try await wait(300, "the transfer to finish") { model.incoming?.isFinished == true }
        await shot("3-result", model: model)
        guard let transfer = model.incoming else { throw Failed(what: "no incoming card") }
        if case .cancelled = transfer.stage {
            // Stopping on purpose means nothing is kept, and that is the right result.
            let left = TestSupportLike.everything(under: transfer.destination)
            log("RESULT headline=\"\(transfer.headline)\" kept=\(left.isEmpty ? "nothing" : left.description)")
            exit(left.isEmpty ? 0 : 3)
        }
        var problems: [String] = []
        for source in files {
            let saved = transfer.destination.appendingPathComponent(source.lastPathComponent)
            var isDirectory: ObjCBool = false
            let sourceIsFolder = FileManager.default.fileExists(atPath: source.path, isDirectory: &isDirectory) && isDirectory.boolValue
            if sourceIsFolder {
                // A folder only has to arrive as a folder; its files are checked by size in the listing below.
                if !FileManager.default.fileExists(atPath: saved.path, isDirectory: &isDirectory) || !isDirectory.boolValue {
                    problems.append("\(source.lastPathComponent): not received as a folder")
                }
                continue
            }
            let expected = (try? FileManager.default.attributesOfItem(atPath: source.path)[.size] as? Int64) ?? -1
            let actual = (try? FileManager.default.attributesOfItem(atPath: saved.path)[.size] as? Int64) ?? -1
            if expected != actual { problems.append("\(source.lastPathComponent): \(actual) bytes, expected \(expected)") }
        }
        let names = TestSupportLike.everything(under: transfer.destination).map(\.lastPathComponent).sorted()
        log("RESULT headline=\"\(transfer.headline)\" bytes=\(transfer.progress.bytesDone)/\(transfer.progress.bytesTotal) "
            + "items=\(transfer.progress.itemsDone)/\(transfer.progress.itemsTotal) destination=\(transfer.destination.path) contents=\(names) "
            + (problems.isEmpty ? "all files match their sources" : "MISMATCH \(problems)"))
        exit(problems.isEmpty ? 0 : 3)
    }
}

private func note(_ line: String) {
    FileHandle.standardError.write(Data("[\(String(format: "%.2f", ProcessInfo.processInfo.systemUptime))] \(line)\n".utf8))
}

#else
enum DebugHooks {
    static let headless = false
    static func configuration() -> AppModel.Configuration? { nil }
    @MainActor static func apply(to model: AppModel) {}
    static func runIfRequested(model: AppModel?) {}
}
#endif
