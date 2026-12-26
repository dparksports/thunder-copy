import AppKit
import SwiftUI
import ThunderCopyCore

/// Ambient menu bar presence so users can monitor cable readiness, see background
/// transfer progress, paste copied files, or open ThunderCopy with one click.
struct MenuBarContent: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Text(model.connection.title)
        if !model.connection.detail.isEmpty {
            Text(model.connection.detail)
        }

        if let outgoing = model.outgoing, !outgoing.isFinished {
            Divider()
            Text(progressSummary(headline: outgoing.headline, fraction: outgoing.progress.fraction))
            Button("Cancel Sending") { model.cancelSending() }
        }
        if let incoming = model.incoming, !incoming.isFinished {
            Divider()
            Text(progressSummary(headline: incoming.headline, fraction: incoming.progress.fraction))
            Button("Stop Receiving") { model.cancelReceiving() }
        }

        Divider()

        Button("Open ThunderCopy") {
            openMainWindow()
        }

        Button("Send Files…") {
            openMainWindow()
            Panel.chooseItems(for: model)
        }
        .disabled(model.hasActiveTransfer)

        pasteButton

        Button("Show Received Files") {
            model.revealDestination()
        }

        if !model.peers.isEmpty {
            Divider()
            Section("Nearby Macs") {
                ForEach(model.peers) { peer in
                    Button("\(peer.name) — \(peer.link.label)") {
                        openMainWindow()
                        if model.canSend {
                            model.send(to: peer)
                        }
                    }
                }
            }
        }

        Divider()

        SettingsLink {
            Text("Settings…")
        }
        .simultaneousGesture(TapGesture().onEnded {
            NSApp.activate(ignoringOtherApps: true)
        })

        Button("Quit ThunderCopy") {
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q")
    }

    @ViewBuilder private var pasteButton: some View {
        let copied = PasteboardFiles.fileURLs()
        if !copied.isEmpty {
            let label = copied.count == 1
                ? "Paste “\(copied[0].lastPathComponent)” to Send"
                : "Paste \(copied.count) Copied Items to Send"
            Button(label) {
                model.addSelection(copied)
                openMainWindow()
            }
            .disabled(model.hasActiveTransfer)
        }
    }

    private func openMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        NotificationCenter.default.post(name: .openMainWindow, object: nil)
    }

    private func progressSummary(headline: String, fraction: Double) -> String {
        let percent = Int((max(0, min(1, fraction)) * 100).rounded())
        return "\(headline) · \(percent)%"
    }
}

/// System SF Symbol for the menu bar status item, adapting cleanly to current link and transfer state.
@MainActor
func menuBarSymbol(for model: AppModel?) -> String {
    guard let model else { return "bolt.slash" }
    if model.hasActiveTransfer { return "arrow.up.arrow.down.circle.fill" }
    if model.problem != nil || model.link.localNetworkDenied { return "bolt.slash" }
    if model.peers.contains(where: { $0.link == .thunderbolt }) || model.link.cableConnected { return "bolt.fill" }
    return "bolt"
}
