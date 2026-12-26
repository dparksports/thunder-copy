import AppKit
import SwiftUI
import ThunderCopyCore

// Building blocks shared by the window, the cards and the request sheet.

extension ConnectionPresentation.Tone {
    var color: Color {
        switch self {
        case .good: return .green
        case .neutral: return .secondary
        case .warning: return .orange
        case .critical: return .red
        }
    }

    var tint: Color {
        switch self {
        case .good: return Color.green.opacity(0.09)
        case .neutral: return Color(nsColor: .controlBackgroundColor)
        case .warning: return Color.orange.opacity(0.09)
        case .critical: return Color.red.opacity(0.10)
        }
    }
}

extension LinkKind {
    var symbol: String {
        switch self {
        case .thunderbolt: return "bolt.fill"
        case .wifi: return "wifi"
        case .ethernet: return "network"
        case .other: return "antenna.radiowaves.left.and.right"
        }
    }
}

extension View {
    /// A grouped surface with a subtle macOS hairline border, matching System Settings and Finder cards.
    func card() -> some View {
        self
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 1)
            )
    }
}

/// Hardware-accurate Mac icon inside a calm rounded badge, matching AirDrop and Finder's sidebar.
struct DeviceIconBadge: View {
    let model: String?
    let name: String
    var size: CGFloat = 34
    var highlighted: Bool = false

    private var symbol: String {
        Format.deviceSymbol(model: model, name: name)
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                .fill(highlighted ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.10))
            Image(systemName: symbol)
                .font(.system(size: size * 0.50, weight: .regular))
                .foregroundStyle(highlighted ? Color.accentColor : Color.secondary)
                .symbolRenderingMode(.hierarchical)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Compact transport pill showing Thunderbolt (accented) vs. Wi-Fi / Ethernet.
struct LinkBadge: View {
    let link: LinkKind

    var body: some View {
        Label(link.label, systemImage: link.symbol)
            .font(.caption)
            .fontWeight(link == .thunderbolt ? .medium : .regular)
            .foregroundStyle(link == .thunderbolt ? Color.accentColor : Color.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(
                Capsule()
                    .fill(link == .thunderbolt ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.10))
            )
    }
}

/// Transparent indicator shown whenever AES-GCM is skipped over a wired link.
struct UnencryptedBadge: View {
    var body: some View {
        Label("Unencrypted · SHA-256", systemImage: "lock.open")
            .font(.caption)
            .fontWeight(.medium)
            .foregroundStyle(.orange)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.orange.opacity(0.12)))
    }
}

/// The one line at the top of the window: what's going on and what to do next.
struct ConnectionBar: View {
    let connection: ConnectionPresentation

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: connection.symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(connection.tone.color)
                .symbolRenderingMode(.hierarchical)
            VStack(alignment: .leading, spacing: 1) {
                Text(connection.title)
                    .font(.callout)
                    .fontWeight(.semibold)
                Text(connection.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            if let action = connection.action {
                Button(action.title) { NSWorkspace.shared.open(action.url) }
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(connection.tone.tint)
        .accessibilityElement(children: .combine)
    }
}

/// The empty state: a clear target that welcomes drag-and-drop, ⌘V paste, or choosing files.
struct DropZone: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Stored private var targeted = false

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: targeted ? "arrow.down.doc.fill" : "square.and.arrow.up")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(targeted ? Color.accentColor : Color.secondary)
                .symbolRenderingMode(.hierarchical)
                .scaleEffect(targeted && !reduceMotion ? 1.08 : 1.0)
            Text(targeted ? "Release to add files" : "Drag files or folders here to send")
                .font(.title3)
                .fontWeight(.medium)
            Text("Or paste copied items from Finder with ⌘V.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("Choose Files…") { Panel.chooseItems(for: model) }
                .buttonStyle(.borderedProminent)
                .padding(.top, 6)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
        .padding(.horizontal, 16)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(targeted ? Color.accentColor.opacity(0.09) : Color(nsColor: .controlBackgroundColor))
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(style: StrokeStyle(lineWidth: targeted ? 2 : 1.5, dash: targeted ? [] : [6, 4]))
                .foregroundStyle(targeted ? Color.accentColor : Color.secondary.opacity(0.35))
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: targeted)
        .dropDestination(for: URL.self) { urls, _ in
            model.addSelection(urls.filter(\.isFileURL))
            return true
        } isTargeted: { targeted = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Files to send")
        .accessibilityHint("Drag files here, paste from Finder with Command-V, or use the Choose Files button")
    }
}

/// What's about to be sent. Accepts additional drops with live visual targeting feedback.
struct SelectionList: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Stored private var targeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(model.selection) { item in
                SelectionRow(item: item)
            }
            Divider()
                .padding(.vertical, 4)
            HStack(spacing: 8) {
                if targeted {
                    Label("Drop to add more items", systemImage: "plus.circle.fill")
                        .foregroundStyle(Color.accentColor)
                        .fontWeight(.medium)
                } else {
                    summary
                }
                Spacer()
                Button("Add More…") { Panel.chooseItems(for: model) }
                    .controlSize(.small)
                Button("Clear") { model.clearSelection() }
                    .controlSize(.small)
            }
            .font(.callout)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(targeted ? Color.accentColor.opacity(0.08) : Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    targeted ? Color.accentColor : Color(nsColor: .separatorColor).opacity(0.45),
                    lineWidth: targeted ? 2 : 1
                )
        )
        .animation(reduceMotion ? nil : .snappy(duration: 0.16), value: targeted)
        .dropDestination(for: URL.self) { urls, _ in
            model.addSelection(urls.filter(\.isFileURL))
            return true
        } isTargeted: { targeted = $0 }
    }

    @ViewBuilder private var summary: some View {
        if let info = model.selectionInfo {
            Text("\(Format.items(info)) · \(Format.bytes(info.bytes))")
                .foregroundStyle(.secondary)
                .monospacedDigit()
        } else if let problem = model.selectionProblem {
            Label(problem, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
                .lineLimit(2)
        } else {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Measuring…").foregroundStyle(.secondary)
            }
        }
    }
}

struct SelectionRow: View {
    @Environment(AppModel.self) private var model
    let item: SelectionItem
    @Stored private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: item.url.path))
                .resizable()
                .frame(width: 20, height: 20)
            Text(item.name)
                .lineLimit(1)
                .truncationMode(.middle)
            if item.isDirectory {
                Text("Folder")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button {
                model.removeSelection(item)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(hovering ? Color.primary.opacity(0.65) : Color.secondary.opacity(0.75))
            }
            .buttonStyle(.borderless)
            .help("Remove \(item.name)")
            .accessibilityLabel("Remove \(item.name)")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(hovering ? Color.primary.opacity(0.04) : Color.clear)
        )
        .onHover { hovering = $0 }
    }
}

/// Who can be sent to right now, or what to do until someone can.
struct NearbyMacs: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Nearby Macs")
                .font(.headline)
            if model.peers.isEmpty {
                WaitingCard()
            } else {
                VStack(spacing: 0) {
                    ForEach(model.peers) { peer in
                        PeerRow(peer: peer)
                        if peer.id != model.peers.last?.id {
                            Divider()
                                .padding(.horizontal, 6)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color(nsColor: .controlBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 1)
                )
            }
        }
    }
}

struct PeerRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let peer: Peer
    @Stored private var targeted = false

    var body: some View {
        HStack(spacing: 12) {
            DeviceIconBadge(
                model: peer.deviceModel,
                name: peer.name,
                size: 36,
                highlighted: targeted || peer.link == .thunderbolt
            )
            VStack(alignment: .leading, spacing: 3) {
                Text(peer.name)
                    .fontWeight(.medium)
                if targeted {
                    Text("Drop to send right away")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                        .fontWeight(.medium)
                } else {
                    Label(peer.link.label, systemImage: peer.link.symbol)
                        .font(.caption)
                        .foregroundStyle(peer.link == .thunderbolt ? Color.accentColor : Color.secondary)
                }
            }
            Spacer()
            if targeted {
                Label("Send", systemImage: "paperplane.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.accentColor.opacity(0.14)))
            } else {
                // With one Mac nearby its Send button is the obvious thing to click;
                // with several, none of them claims to be the default.
                Button("Send") { model.send(to: peer) }
                    .buttonStyle(model.peers.count == 1 ? AnyPrimitiveButtonStyle.prominent : AnyPrimitiveButtonStyle.plain)
                    .disabled(!model.canSend)
                    .help(sendHelp)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(targeted ? Color.accentColor.opacity(0.10) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(targeted ? Color.accentColor : Color.clear, lineWidth: 1.5)
        )
        .animation(reduceMotion ? nil : .snappy(duration: 0.16), value: targeted)
        .dropDestination(for: URL.self) { urls, _ in
            model.drop(urls.filter(\.isFileURL), on: peer)
            return true
        } isTargeted: { targeted = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(peer.name), connected \(peer.link.connectionPhrase)")
    }

    private var sendHelp: Text {
        model.selection.isEmpty ? Text("Choose files first, or drop them directly onto \(peer.name)") : Text("Send to \(peer.name)")
    }
}

/// Selects a button style from a value, which `.buttonStyle(_:)` can't do directly.
private enum AnyPrimitiveButtonStyle: PrimitiveButtonStyle {
    case prominent, plain

    @ViewBuilder func makeBody(configuration: Configuration) -> some View {
        switch self {
        case .prominent:
            Button(action: configuration.trigger) { configuration.label }.buttonStyle(.borderedProminent)
        case .plain:
            Button(action: configuration.trigger) { configuration.label }.buttonStyle(.bordered)
        }
    }
}

/// Nothing found yet: says so, and lists only the steps that still matter.
struct WaitingCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ProgressView()
                .controlSize(.small)
                .padding(.top, 3)
            VStack(alignment: .leading, spacing: 10) {
                Text("Waiting for another Mac")
                    .fontWeight(.medium)
                // The status line above already says what's wrong; the steps say what to do.
                ForEach(model.setupSteps) { step in
                    StepRow(step: step)
                }
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 1)
        )
    }
}

struct StepRow: View {
    let step: SetupStep

    var body: some View {
        HStack(spacing: 8) {
            marker
                .frame(width: 14)
            Text(step.text)
            if let action = step.action {
                Spacer(minLength: 8)
                Button(action.title) { NSWorkspace.shared.open(action.url) }
                    .controlSize(.small)
            }
        }
        .foregroundStyle(step.state == .needsAttention ? Color.primary : Color.secondary)
    }

    @ViewBuilder private var marker: some View {
        switch step.state {
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .needsAttention:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .waiting:
            // The step we're actively waiting on spins; one waiting on the person just sits.
            if step.id == "open" {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: "circle")
            }
        }
    }
}

/// Bytes so far, how fast, and how long is left, in plain numbers.
struct ProgressBlock: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let progress: ProgressTracker.Snapshot
    let bytesPerSecond: Double?
    let secondsRemaining: TimeInterval?

    private var detail: String {
        [Format.speed(bytesPerSecond), Format.timeRemaining(secondsRemaining)].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ProgressView(value: progress.fraction)
                .progressViewStyle(.linear)
                .animation(nil, value: progress.fraction)
            HStack(alignment: .firstTextBaseline) {
                Text("\(Format.bytes(progress.bytesDone)) of \(Format.bytes(progress.bytesTotal))")
                    .contentTransition(reduceMotion ? .identity : .numericText())
                Spacer()
                Text(detail.isEmpty ? " " : detail)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .contentTransition(reduceMotion ? .identity : .numericText())
            }
            if let current = progress.currentPath.last, progress.bytesDone < progress.bytesTotal {
                HStack(spacing: 8) {
                    Text(current)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if progress.itemsTotal > 1 {
                        Spacer(minLength: 8)
                        Text("\(progress.itemsDone) of \(progress.itemsTotal) items")
                            .monospacedDigit()
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .monospacedDigit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Progress")
        .accessibilityValue("\(Int(progress.fraction * 100)) percent, \(Format.bytes(progress.bytesDone)) of \(Format.bytes(progress.bytesTotal))")
    }
}

/// The six digits to compare with the other Mac's screen.
struct PairingCode: View {
    let code: String
    let peerName: String

    var body: some View {
        VStack(spacing: 8) {
            Text(Format.pairingCode(code))
                .font(.system(size: 32, weight: .semibold, design: .rounded))
                .tracking(2)
                .monospacedDigit()
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor).opacity(0.65))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 1)
                )
            Text("Make sure this code matches the one on \(peerName).")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Pairing code \(code.map(String.init).joined(separator: " "))")
    }
}

/// How a transfer ended: a colored mark and a line of explanation.
struct ResultMark: View {
    enum Kind {
        case success, failure, neutral
        var symbol: String {
            switch self {
            case .success: return "checkmark.circle.fill"
            case .failure: return "exclamationmark.triangle.fill"
            case .neutral: return "info.circle"
            }
        }
        var color: Color {
            switch self {
            case .success: return .green
            case .failure: return .orange
            case .neutral: return .secondary
            }
        }
    }

    let kind: Kind
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: kind.symbol)
                .foregroundStyle(kind.color)
            Text(text)
        }
        .font(.callout)
    }
}

/// The row of buttons at the bottom of a card: the safe way out on the left, the next step on the right.
struct CardButtons: View {
    enum Action {
        case secondary(String, () -> Void)
        case primary(String, () -> Void)
    }

    let actions: [Action]

    var body: some View {
        HStack {
            ForEach(Array(actions.enumerated()), id: \.offset) { _, action in
                switch action {
                case .secondary(let title, let handler):
                    Button(title, action: handler)
                case .primary(let title, let handler):
                    Button(title, action: handler)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}
