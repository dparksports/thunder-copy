import SwiftUI
import ThunderCopyCore

/// ThunderCopy ▸ Settings (⌘,). Everything here is optional; the window works without touching it.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Stored private var name = ""
    @Stored private var asksEveryTime = true
    @FocusState private var nameFocused: Bool

    var body: some View {
        Form {
            Section("This Mac") {
                LabeledContent("Name other Macs see") {
                    TextField("Name", text: $name, prompt: Text(""))
                        .labelsHidden()
                        .multilineTextAlignment(.leading)
                        .frame(width: 220)
                        .focused($nameFocused)
                        .onSubmit { model.setDeviceName(name) }
                }
            }

            Section("Received Files") {
                LabeledContent("Save to") {
                    HStack(spacing: 8) {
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

            Section("Trusted Macs") {
                if model.trusted.isEmpty {
                    Text("No trusted Macs yet. The first transfer from a Mac shows a code. Once you've compared it with the code on that Mac's screen, the Mac is trusted.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.trusted) { peer in
                        TrustedRow(peer: peer)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: 460)
        .onAppear { load() }
        .onChange(of: nameFocused) { _, focused in
            if !focused { model.setDeviceName(name) }
        }
        .onChange(of: asksEveryTime) { _, asks in
            model.setAcceptsFromTrustedAutomatically(!asks)
        }
    }

    private func load() {
        name = model.settings.deviceName
        asksEveryTime = !model.settings.acceptsFromTrustedAutomatically
    }
}

struct TrustedRow: View {
    @Environment(AppModel.self) private var model
    let peer: TrustedPeer

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(peer.name)
                Text("Paired on \(peer.addedAt.formatted(date: .abbreviated, time: .omitted))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Remove") { model.forget(peer) }
                .help("Forget this Mac. It will have to pair again.")
        }
    }
}
