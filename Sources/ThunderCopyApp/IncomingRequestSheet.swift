import AppKit
import SwiftUI
import ThunderCopyCore

/// The question this Mac asks before it takes files from another Mac.
struct IncomingRequestSheet: View {
    @Environment(AppModel.self) private var model
    let request: IncomingRequest
    @Stored private var showsHelp = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 14) {
                DeviceIconBadge(model: nil, name: request.peer.name, size: 46, highlighted: true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(request.peer.name) wants to send you files")
                        .font(.title3)
                        .fontWeight(.semibold)
                    Text("\(Format.items(request.info)) · \(Format.bytes(request.info.bytes))")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Text(Format.list(request.names))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Save to")
                    .font(.callout)
                    .fontWeight(.medium)
                HStack(spacing: 8) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: request.destination.path))
                        .resizable()
                        .frame(width: 18, height: 18)
                    Text(Format.abbreviatedPath(request.destination))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Change…") {
                        Panel.chooseDestination { url in model.changeIncomingDestination(to: url) }
                    }
                    .controlSize(.small)
                }
                if request.status.isReady, let free = request.status.freeBytes {
                    Text("\(Format.bytes(free)) available on \(request.status.volumeName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }

            if let code = request.pairingCode {
                PairingCode(code: code, peerName: request.peer.name)
            }

            if request.requestsUnencrypted && model.settings.unencryptedOnWired {
                HStack(spacing: 8) {
                    UnencryptedBadge()
                    Text("Wired bare-metal mode: AES-GCM skipped, every file still SHA-256 verified.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let message = request.status.message {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.callout)
            }

            HStack {
                Button {
                    showsHelp = true
                } label: {
                    Image(systemName: "questionmark.circle")
                }
                .buttonStyle(.borderless)
                .help("About this request")
                .accessibilityLabel("Help")
                .popover(isPresented: $showsHelp, arrowEdge: .bottom) {
                    helpText
                        .frame(width: 300)
                        .padding()
                }
                Spacer()
                Button("Decline") { model.declineIncoming() }
                    .keyboardShortcut(.cancelAction)
                Button("Accept") { model.acceptIncoming() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!request.canAccept)
            }
        }
        .padding(24)
        .frame(width: 460)
    }

    private var helpText: Text {
        var text = "Someone at \(request.peer.name) chose files to send to this Mac. Accept to save them in the folder shown. Decline and nothing is saved."
        if request.pairingCode != nil {
            text += " The code proves you're talking to that Mac and not an imitator: it must match the code on \(request.peer.name)'s screen. If it doesn't, decline."
        }
        return Text(text)
    }
}
