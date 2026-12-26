import AppKit
import SwiftUI
import ThunderCopyCore
import UniformTypeIdentifiers

extension Notification.Name {
    /// Asks the app to bring its window back (an offer arrived while it was closed).
    static let openMainWindow = Notification.Name("ThunderCopyOpenMainWindow")
}

/// The one live model. `static let` makes it exactly once per process, however
/// often SwiftUI rebuilds the App value.
@MainActor
enum Live {
    static let boot = Boot.run()
    static var model: AppModel? { boot.model }
    static var failure: String? { boot.failure }
    static let dockProgress = DockProgressController()
    static let feedback = FeedbackController()
}

@main
struct ThunderCopyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("ThunderCopy", id: "main") {
            if DebugHooks.headless {
                // Test and render-check runs: no window ever reaches the screen.
                InvisibleWindow()
            } else {
                RootView(model: Live.model, failure: Live.failure)
            }
        }
        .defaultSize(width: 560, height: 640)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified)
        .commands { ThunderCopyCommands() }

        MenuBarExtra(isInserted: .constant(!DebugHooks.headless)) {
            if let model = Live.model {
                MenuBarContent().environment(model)
            } else {
                Text(Live.failure ?? "ThunderCopy couldn't start.")
                Divider()
                Button("Quit ThunderCopy") { NSApp.terminate(nil) }
            }
        } label: {
            MenuBarIconLabel(model: Live.model)
        }
        .menuBarExtraStyle(.menu)

        Settings {
            if let model = Live.model {
                SettingsView().environment(model)
            } else {
                Text(Live.failure ?? "ThunderCopy couldn't start.")
                    .padding(40)
            }
        }
    }
}

/// Reactive label view so SwiftUI tracks `@Observable` changes on `AppModel` for the menu bar icon.
private struct MenuBarIconLabel: View {
    let model: AppModel?

    var body: some View {
        Image(systemName: menuBarSymbol(for: model))
            .accessibilityLabel("ThunderCopy")
    }
}

/// Makes the window it lives in invisible from the moment that window is built.
struct InvisibleWindow: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Cloak() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class Cloak: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.alphaValue = 0
            window?.ignoresMouseEvents = true
        }
    }
}

struct ThunderCopyCommands: Commands {
    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Send Files…") {
                if let model = Live.model { Panel.chooseItems(for: model) }
            }
            .keyboardShortcut("o")
            .disabled(Live.hasActiveTransfer)

            Button("Paste Files to Send") {
                guard let model = Live.model, !model.hasActiveTransfer else { return }
                let urls = PasteboardFiles.fileURLs()
                if !urls.isEmpty { model.addSelection(urls) }
            }
            .keyboardShortcut("v", modifiers: [.command, .shift])
            .disabled(Live.hasActiveTransfer)
        }
        // The View menu would otherwise be empty; this is the one thing worth showing.
        CommandGroup(after: .toolbar) {
            Button("Show Received Files") { Live.model?.revealDestination() }
                .keyboardShortcut("o", modifiers: [.command, .shift])
        }
        CommandMenu("Transfer") {
            Button("Cancel Sending") { Live.model?.cancelSending() }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(!Live.isSending)
            Button("Stop Receiving") { Live.model?.cancelReceiving() }
                .keyboardShortcut(".", modifiers: [.command, .shift])
                .disabled(!Live.isReceiving)
        }
        CommandGroup(replacing: .help) {
            Button("ThunderCopy Help") { NSWorkspace.shared.open(URL(string: "https://github.com/dparksports/thunder-copy#readme")!) }
        }
    }
}

extension Live {
    static var isSending: Bool { model?.outgoing?.isFinished == false }
    static var isReceiving: Bool { model?.incoming?.isFinished == false }
    static var hasActiveTransfer: Bool { model?.hasActiveTransfer == true }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var reopenObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Expose "Send with ThunderCopy" in Finder's Services menu.
        NSApp.servicesProvider = self
        if let model = Live.model {
            Live.dockProgress.start(observing: model)
            Live.feedback.attach(to: model)
        }

        // An offer arrived: bring the window back if the person closed it.
        reopenObserver = NotificationCenter.default.addObserver(forName: .openMainWindow, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                Self.bringMainWindowFront()
            }
        }
        DebugHooks.runIfRequested(model: Live.model)
    }

    /// Files opened with ThunderCopy, or dropped on its Dock icon.
    func application(_ application: NSApplication, open urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty else { return }
        MainActor.assumeIsolated {
            Live.model?.addSelection(files)
            NSApp.activate(ignoringOtherApps: true)
            Self.bringMainWindowFront()
        }
    }

    /// Finder → Services → Send with ThunderCopy.
    @objc func sendFilesFromService(
        _ pasteboard: NSPasteboard,
        userData: String,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        let files = PasteboardFiles.fileURLs(from: pasteboard)
        guard !files.isEmpty else { return }
        MainActor.assumeIsolated {
            Live.model?.addSelection(files)
            NSApp.activate(ignoringOtherApps: true)
            Self.bringMainWindowFront()
        }
    }

    /// Closing the window leaves ThunderCopy running, so other Macs can still send to this one.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        if let reopenObserver { NotificationCenter.default.removeObserver(reopenObserver) }
        MainActor.assumeIsolated {
            Live.dockProgress.stop()
            Live.model?.stop()
        }
    }

    @MainActor
    private static func bringMainWindowFront() {
        let windows = NSApp.windows
        let window = windows.first { $0.identifier?.rawValue == "main" } ?? windows.first { $0.canBecomeKey }
        window?.makeKeyAndOrderFront(nil)
    }
}

@MainActor
enum Boot {
    struct Result {
        let model: AppModel?
        let failure: String?
    }

    static func run() -> Result {
        if DebugHooks.headless { NSApplication.shared.setActivationPolicy(.accessory) }
        do {
            let model = try AppModel(configuration: DebugHooks.configuration() ?? AppModel.Configuration())
            DebugHooks.apply(to: model)
            model.onAttentionNeeded = {
                guard !DebugHooks.headless else { return }
                // An offer needs an answer within two minutes, so it's worth interrupting for.
                NSApp.activate(ignoringOtherApps: true)
                NSApp.requestUserAttention(.criticalRequest)
                NotificationCenter.default.post(name: .openMainWindow, object: nil)
            }
            model.onReveal = { url in
                // "Show in Finder": select the item, or open the folder it's in.
                if FileManager.default.fileExists(atPath: url.path) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } else {
                    NSWorkspace.shared.open(url.deletingLastPathComponent())
                }
            }
            return Result(model: model, failure: nil)
        } catch {
            let message = "ThunderCopy couldn't open its own files in \(Format.abbreviatedPath(AppModel.defaultDataDirectory)). "
                + "Move that folder aside and reopen ThunderCopy. (\(error.localizedDescription))"
            return Result(model: nil, failure: message)
        }
    }
}

extension AppModel {
    func revealDestination() {
        onReveal?(settings.destination)
    }
}

/// The standard open panel, for picking files to send and a folder to receive into.
@MainActor
enum Panel {
    static func chooseItems(for model: AppModel) {
        let panel = NSOpenPanel()
        panel.title = "Send Files"
        panel.message = "Choose the files or folders to send."
        panel.prompt = "Send"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.begin { response in
            guard response == .OK, !panel.urls.isEmpty else { return }
            let urls = panel.urls
            Task { @MainActor in model.addSelection(urls) }
        }
    }

    static func chooseDestination(_ handler: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.title = "Choose a Folder"
        panel.message = "Choose where files sent to this Mac are saved."
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            handler(url)
        }
    }
}

struct RootView: View {
    let model: AppModel?
    let failure: String?

    var body: some View {
        if let model {
            MainView()
                .environment(model)
                .frame(minWidth: 520, idealWidth: 560, minHeight: 480, idealHeight: 640)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                Text("ThunderCopy couldn't start")
                    .font(.title2)
                    .fontWeight(.semibold)
                Text(failure ?? "")
                    .foregroundStyle(.secondary)
            }
            .padding(28)
            .frame(width: 460)
        }
    }
}

/// The window: a status line, then whatever is in flight, then the way to send.
struct MainView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Stored private var showsDiagnostics = false

    var body: some View {
        VStack(spacing: 0) {
            ConnectionBar(connection: model.connection)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let outgoing = model.outgoing {
                        OutgoingCard(transfer: outgoing)
                            .transition(.opacity.combined(with: .scale(scale: 0.98)))
                    }
                    if let incoming = model.incoming {
                        IncomingCard(transfer: incoming)
                            .transition(.opacity.combined(with: .scale(scale: 0.98)))
                    }
                    // While something is moving, the way to send more steps aside.
                    if !model.hasActiveTransfer {
                        SendSection()
                            .transition(.opacity)
                    }
                }
                .padding(20)
                // A window widened by hand keeps the cards at a readable width, centred.
                .frame(maxWidth: 680)
                .frame(maxWidth: .infinity, alignment: .top)
                .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: model.hasActiveTransfer)
                .animation(reduceMotion ? nil : .snappy(duration: 0.20), value: model.selection.isEmpty)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    Panel.chooseItems(for: model)
                } label: {
                    Label("Send Files", systemImage: "plus")
                }
                .disabled(model.hasActiveTransfer)
                .help("Choose files or folders to send (⌘O)")

                Button {
                    model.revealDestination()
                } label: {
                    Label("Received Files", systemImage: "folder")
                }
                .help("Show received files in Finder (⇧⌘O)")

                Button {
                    showsDiagnostics.toggle()
                } label: {
                    Label("Link Details", systemImage: "info.circle")
                }
                .help("Show Thunderbolt and connection details")
                .popover(isPresented: $showsDiagnostics, arrowEdge: .bottom) {
                    LinkDiagnosticsPopover()
                        .environment(model)
                }
            }
        }
        .onPasteCommand(of: [.fileURL]) { providers in
            guard !model.hasActiveTransfer else { return }
            Task { @MainActor in
                let urls = await PasteboardFiles.loadURLs(from: providers)
                if !urls.isEmpty { model.addSelection(urls) }
            }
        }
        .sheet(item: Binding(
            get: { model.incomingRequest },
            // The sheet only goes away without an answer if the system takes it down; that's a decline.
            set: { if $0 == nil { model.closeIncomingRequest() } }
        )) { request in
            IncomingRequestSheet(request: request)
        }
        .alert(model.alert?.title ?? "", isPresented: isShowingAlert, presenting: model.alert) { alert in
            ForEach(alert.actions) { action in
                Button(action.title) {
                    model.alert = nil
                    action.handler()
                }
            }
        } message: { alert in
            Text(alert.message)
        }
        .onAppear { model.start() }
    }

    private var isShowingAlert: Binding<Bool> {
        Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })
    }
}

struct SendSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if model.selection.isEmpty { DropZone() } else { SelectionList() }
            NearbyMacs()
        }
    }
}
