import AppKit
import SwiftUI
import ThunderCopyCore

/// ThunderCopy ▸ Settings (⌘,). Standard macOS tabbed preferences window;
/// everything here is optional and the app works cleanly without touching it.
struct SettingsView: View {
    enum Tab: Hashable {
        case general, trusted, network
    }

    @Environment(AppModel.self) private var model
    @Stored private var tab: Tab

    init(initialTab: Tab = .general) {
        _tab = Stored(wrappedValue: initialTab)
    }

    var body: some View {
        TabView(selection: $tab) {
            GeneralSettingsTab()
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(Tab.general)

            TrustedMacsSettingsTab()
                .tabItem { Label("Trusted Macs", systemImage: "lock.shield") }
                .tag(Tab.trusted)

            NetworkSettingsTab()
                .tabItem { Label("Network", systemImage: "bolt.horizontal") }
                .tag(Tab.network)
        }
        .frame(width: 560, height: 480)
    }
}

private struct GeneralSettingsTab: View {
    @Environment(AppModel.self) private var model
    @Stored private var name = ""
    @Stored private var asksEveryTime = true
    @Stored private var playsSounds = true
    @FocusState private var nameFocused: Bool

    var body: some View {
        Form {
            Section("This Mac") {
                LabeledContent("Name other Macs see") {
                    TextField("Name", text: $name, prompt: Text(""))
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 240)
                        .focused($nameFocused)
                        .onSubmit { model.setDeviceName(name) }
                }
            }

            Section("Received Files") {
                LabeledContent("Save to") {
                    HStack(spacing: 8) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: model.settings.destination.path))
                            .resizable()
                            .frame(width: 16, height: 16)
                        Text(Format.abbreviatedPath(model.settings.destination))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Button("Change…") {
                            Panel.chooseDestination { url in model.setDestination(url) }
                        }
                    }
                }
                Toggle("Ask every time, even for trusted Macs", isOn: $asksEveryTime)
                Text("A trusted Mac is one you've paired with before. Turn this off to receive from those Macs without a prompt. You can still stop a transfer while it's in progress.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("Feedback") {
                Toggle("Play sounds for transfers", isOn: $playsSounds)
                Text("Plays subtle system sounds when an incoming request arrives or a transfer completes.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { load() }
        .onChange(of: nameFocused) { _, focused in
            if !focused { model.setDeviceName(name) }
        }
        .onChange(of: asksEveryTime) { _, asks in
            model.setAcceptsFromTrustedAutomatically(!asks)
        }
        .onChange(of: playsSounds) { _, plays in
            model.setPlaysSounds(plays)
        }
    }

    private func load() {
        name = model.settings.deviceName
        asksEveryTime = !model.settings.acceptsFromTrustedAutomatically
        playsSounds = model.settings.playsSounds
    }
}

private struct TrustedMacsSettingsTab: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Form {
            Section("Paired Macs") {
                if model.trusted.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("No trusted Macs yet")
                            .fontWeight(.medium)
                        Text("The first transfer from a Mac shows a six-digit code. Once you've compared it with the code on that Mac's screen, the Mac is pinned and trusted here.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                } else {
                    ForEach(model.trusted) { peer in
                        TrustedRow(peer: peer)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct TrustedRow: View {
    @Environment(AppModel.self) private var model
    let peer: TrustedPeer
    @Stored private var confirmingForget = false

    var body: some View {
        HStack(spacing: 10) {
            DeviceIconBadge(model: nil, name: peer.name, size: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(peer.name)
                HStack(spacing: 6) {
                    Text("Paired on \(peer.addedAt.formatted(date: .abbreviated, time: .omitted))")
                    Text("·")
                    Text(String(peer.fingerprint.prefix(12)))
                        .font(.system(.caption, design: .monospaced))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Remove") { confirmingForget = true }
                .help("Forget this Mac. It will have to pair again.")
        }
        .confirmationDialog(
            "Forget “\(peer.name)”?",
            isPresented: $confirmingForget,
            titleVisibility: .visible
        ) {
            Button("Forget Mac", role: .destructive) {
                model.forget(peer)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Future transfers with \(peer.name) will require comparing a six-digit pairing code again.")
        }
    }
}

private struct NetworkSettingsTab: View {
    @Environment(AppModel.self) private var model
    @Stored private var copied = false
    @Stored private var unencryptedOnWired = false

    private var thunderboltText: String {
        let link = model.link
        guard link.hasThunderbolt else { return "No Thunderbolt ports detected" }
        let names = (link.thunderboltBridges.isEmpty ? link.thunderboltPorts : link.thunderboltBridges).joined(separator: ", ")
        let state = link.cableConnected ? "Cable connected" : "No cable connected"
        return names.isEmpty ? state : "\(names) (\(state))"
    }

    var body: some View {
        Form {
            Section("Link Status") {
                LabeledContent("Status") {
                    Label(model.connection.title, systemImage: model.connection.symbol)
                        .foregroundStyle(model.connection.tone.color)
                }
                LabeledContent("Thunderbolt Bridge") {
                    Text(thunderboltText)
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Local Network") {
                    if model.problem == .localNetworkDenied || model.link.localNetworkDenied {
                        HStack(spacing: 8) {
                            Text("Blocked")
                                .foregroundStyle(.red)
                            Button("Open System Settings…") {
                                NSWorkspace.shared.open(ConnectionPresentation.localNetworkSettings)
                            }
                            .controlSize(.small)
                        }
                    } else {
                        Text(model.isListening ? "Allowed" : "Starting…")
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Bare-Metal Wired Transfers") {
                Toggle("Skip encryption on Thunderbolt and Ethernet cables", isOn: $unencryptedOnWired)
                Text("Improves throughput on direct wired cables by skipping AES-GCM framing. Both Macs must enable this setting; pairing and per-file SHA-256 verification stay on.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("This Mac's Identity") {
                LabeledContent("Fingerprint") {
                    HStack(spacing: 8) {
                        Text(model.coordinator.identity.fingerprint)
                            .font(.system(.callout, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Button(copied ? "Copied" : "Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(model.coordinator.identity.fingerprint, forType: .string)
                            copied = true
                            Task { @MainActor in
                                try? await Task.sleep(for: .seconds(1.5))
                                copied = false
                            }
                        }
                        .controlSize(.small)
                    }
                }
                Text("ThunderCopy pins this Ed25519 fingerprint on paired Macs so transfers stay mutually authenticated and end-to-end encrypted.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { unencryptedOnWired = model.settings.unencryptedOnWired }
        .onChange(of: unencryptedOnWired) { _, enabled in
            model.setUnencryptedOnWired(enabled)
        }
    }
}
