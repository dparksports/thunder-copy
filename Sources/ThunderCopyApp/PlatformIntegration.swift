import AppKit
import SwiftUI
import ThunderCopyCore
import UniformTypeIdentifiers
import UserNotifications

/// Reads local file URLs copied in Finder (`⌘C`) or passed through Services / paste commands.
enum PasteboardFiles {
    static func fileURLs(from pasteboard: NSPasteboard = .general) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL]) ?? []
        return urls.filter { $0.isFileURL && FileManager.default.fileExists(atPath: $0.path) }
    }

    static func loadURLs(from providers: [NSItemProvider]) async -> [URL] {
        var collected: [URL] = []
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            if let url = await loadFileURL(from: provider), url.isFileURL,
               FileManager.default.fileExists(atPath: url.path) {
                collected.append(url)
            }
        }
        return collected.isEmpty ? fileURLs() : collected
    }

    private static func loadFileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let data = item as? Data, let text = String(data: data, encoding: .utf8),
                   let url = URL(string: text) {
                    continuation.resume(returning: url)
                } else if let url = item as? URL {
                    continuation.resume(returning: url)
                } else if let text = item as? String, let url = URL(string: text) {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}

/// Renders a live macOS-style progress bar over the Dock icon while files are moving,
/// mirroring Finder and Safari, and restores the clean icon when finished.
@MainActor
final class DockProgressController {
    private weak var model: AppModel?
    private var lastFraction: Double?
    private var active = false
    private let progressView = DockProgressView(frame: NSRect(x: 0, y: 0, width: 128, height: 128))

    func start(observing model: AppModel) {
        guard !DebugHooks.headless else { return }
        self.model = model
        refresh()
        watch()
    }

    func stop() {
        model = nil
        clearTile()
    }

    private func watch() {
        guard let model else { return }
        withObservationTracking {
            _ = model.hasActiveTransfer
            _ = model.activeTransferProgress
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.model != nil else { return }
                self.refresh()
                self.watch()
            }
        }
    }

    private func refresh() {
        guard let model else { clearTile(); return }
        guard model.hasActiveTransfer, let fraction = model.activeTransferProgress else {
            if active { clearTile() }
            return
        }
        let clamped = max(0, min(1, fraction))
        // Avoid repainting the Dock icon hundreds of times per second on a 40 Gb/s link.
        if active, let previous = lastFraction, abs(clamped - previous) < 0.005, clamped < 1 {
            return
        }
        lastFraction = clamped
        progressView.icon = NSApp.applicationIconImage
        progressView.fraction = clamped
        if !active {
            active = true
            NSApp.dockTile.contentView = progressView
        }
        NSApp.dockTile.display()
    }

    private func clearTile() {
        active = false
        lastFraction = nil
        NSApp.dockTile.contentView = nil
        NSApp.dockTile.display()
    }
}

private final class DockProgressView: NSView {
    var icon: NSImage?
    var fraction: Double = 0 {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        icon?.draw(in: bounds)

        let barWidth = bounds.width * 0.78
        let barHeight: CGFloat = 12
        let barRect = NSRect(
            x: (bounds.width - barWidth) / 2,
            y: bounds.height * 0.14,
            width: barWidth,
            height: barHeight
        )
        let radius = barHeight / 2

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
        shadow.shadowBlurRadius = 4
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.set()

        let trackPath = NSBezierPath(roundedRect: barRect, xRadius: radius, yRadius: radius)
        NSColor.black.withAlphaComponent(0.62).setFill()
        trackPath.fill()
        NSGraphicsContext.restoreGraphicsState()

        let inset = barRect.insetBy(dx: 1.5, dy: 1.5)
        let fillWidth = max(inset.height, inset.width * CGFloat(fraction))
        let fillRect = NSRect(x: inset.minX, y: inset.minY, width: min(inset.width, fillWidth), height: inset.height)
        let fillPath = NSBezierPath(roundedRect: fillRect, xRadius: inset.height / 2, yRadius: inset.height / 2)
        NSColor.controlAccentColor.setFill()
        fillPath.fill()

        NSColor.white.withAlphaComponent(0.55).setStroke()
        trackPath.lineWidth = 1
        trackPath.stroke()
    }
}

/// Coordinates native macOS user notifications, subtle system sounds, and VoiceOver announcements.
@MainActor
final class FeedbackController: NSObject, UNUserNotificationCenterDelegate {
    private nonisolated static let receivedCategory = "THUNDERCOPY_RECEIVED"
    private nonisolated static let showInFinderAction = "SHOW_IN_FINDER"
    private nonisolated static let revealURLKey = "revealURL"

    private weak var model: AppModel?
    private var notificationsReady = false

    private var canUseUserNotifications: Bool {
        !DebugHooks.headless && Bundle.main.bundleURL.pathExtension == "app"
    }

    func attach(to model: AppModel) {
        self.model = model
        guard !DebugHooks.headless else { return }
        setupNotificationsIfAvailable()
        model.onEvent = { [weak self] event in
            self?.handle(event)
        }
    }

    private func setupNotificationsIfAvailable() {
        guard canUseUserNotifications, !notificationsReady else { return }
        notificationsReady = true
        let center = UNUserNotificationCenter.current()
        center.delegate = self

        let reveal = UNNotificationAction(
            identifier: Self.showInFinderAction,
            title: "Show in Finder",
            options: [.foreground]
        )
        let category = UNNotificationCategory(
            identifier: Self.receivedCategory,
            actions: [reveal],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([category])
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func handle(_ event: AppModel.Event) {
        guard !DebugHooks.headless else { return }
        switch event {
        case .incomingRequest(let peerName, let items):
            playSound(named: "Tink")
            announce("\(peerName) wants to send \(items).")
            if !NSApp.isActive {
                postNotification(
                    title: "\(peerName) wants to send you files",
                    body: items.isEmpty ? "Open ThunderCopy to review and accept." : items
                )
            }

        case .sent(let peerName, let items):
            playSound(named: "Glass")
            announce("Sent \(items) to \(peerName).")
            if !NSApp.isActive {
                postNotification(
                    title: "Sent to \(peerName)",
                    body: items.isEmpty ? "Transfer complete." : "\(items) arrived on \(peerName)."
                )
            }

        case .received(let peerName, let items, let revealURL):
            playSound(named: "Glass")
            announce("Received \(items) from \(peerName).")
            if !NSApp.isActive {
                postNotification(
                    title: "Received from \(peerName)",
                    body: items.isEmpty ? "Saved to \(Format.abbreviatedPath(revealURL))." : "\(items) saved.",
                    category: Self.receivedCategory,
                    userInfo: [Self.revealURLKey: revealURL.path]
                )
            }

        case .failed(let title):
            playSound(named: "Basso")
            announce(title)
        }
    }

    private func playSound(named name: String) {
        guard model?.settings.playsSounds == true else { return }
        NSSound(named: NSSound.Name(name))?.play()
    }

    private func announce(_ message: String) {
        guard !message.isEmpty else { return }
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ]
        )
    }

    private func postNotification(title: String, body: String, category: String? = nil, userInfo: [AnyHashable: Any] = [:]) {
        guard canUseUserNotifications else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if let category { content.categoryIdentifier = category }
        content.userInfo = userInfo
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let actionID = response.actionIdentifier
        let path = response.notification.request.content.userInfo[Self.revealURLKey] as? String
        Task { @MainActor [weak self] in
            if actionID == Self.showInFinderAction, let path {
                self?.model?.onReveal?(URL(fileURLWithPath: path))
            } else {
                NSApp.activate(ignoringOtherApps: true)
                NotificationCenter.default.post(name: .openMainWindow, object: nil)
            }
            completionHandler()
        }
    }
}
