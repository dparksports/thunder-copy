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
        case .good: return Color.green.opacity(0.10)
        case .neutral: return Color(nsColor: .controlBackgroundColor)
        case .warning: return Color.orange.opacity(0.10)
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
    /// A grouped box, the way Settings and System Information group content.
    func card() -> some View {
        self
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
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
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(connection.tone.tint)
        .accessibilityElement(children: .combine)
    }
}

/// The empty state: a big target that says what to do.
struct DropZone: View {
    @Environment(AppModel.self) private var model
    @Stored private var targeted = false

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "square.and.arrow.up")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(targeted ? Color.accentColor : Color.secondary)
            Text("Drag files or folders here to send")
                .font(.title3)
                .fontWeight(.medium)
            Button("Choose Files…") { Panel.chooseItems(for: model) }
                .buttonStyle(.borderedProminent)
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .background {
            RoundedRectangle(cornerRadius: 14)
                .fill(targeted ? Color.accentColor.opacity(0.08) : Color(nsColor: .controlBackgroundColor))
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [7]))
                .foregroundStyle(targeted ? Color.accentColor : Color.secondary.opacity(0.35))
        }
        .dropDestination(for: URL.self) { urls, _ in
            model.addSelection(urls.filter(\.isFileURL))
            return true
        } isTargeted: { targeted = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Files to send")
        .accessibilityHint("Drag files here, or use the Choose Files button")
    }
}

/// What's about to be sent.
struct SelectionList: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(model.selection) { item in
                SelectionRow(item: item)
            }
            Divider()
                .padding(.vertical, 4)
            HStack(spacing: 8) {
                summary
                Spacer()
                Button("Clear") { model.clearSelection() }
            }
            .font(.callout)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
        .dropDestination(for: URL.self) { urls, _ in
            model.addSelection(urls.filter(\.isFileURL))
            return true
        } isTargeted: { _ in }
    }

    @ViewBuilder private var summary: some View {
        if let info = model.selectionInfo {
            Text("\(Format.items(info)) · \(Format.bytes(info.bytes))")
                .foregroundStyle(.secondary)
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
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Remove \(item.name)")
            .accessibilityLabel("Remove \(item.name)")
        }
        .padding(.vertical, 3)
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
                        if peer.id != model.peers.last?.id { Divider() }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
            }
        }
    }
}

struct PeerRow: View {
    @Environment(AppModel.self) private var model
    let peer: Peer

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "laptopcomputer")
                .font(.system(size: 22))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(peer.name)
                    .fontWeight(.medium)
                Label(peer.link.label, systemImage: peer.link.symbol)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            // With one Mac nearby its Send button is the obvious thing to click;
            // with several, none of them claims to be the default.
            Button("Send") { model.send(to: peer) }
                .buttonStyle(model.peers.count == 1 ? AnyPrimitiveButtonStyle.prominent : AnyPrimitiveButtonStyle.plain)
                .disabled(!model.canSend)
                .help(sendHelp)
        }
        .padding(.vertical, 8)
        .dropDestination(for: URL.self) { urls, _ in
            model.drop(urls.filter(\.isFileURL), on: peer)
            return true
        } isTargeted: { _ in }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(peer.name), connected \(peer.link.connectionPhrase)")
    }

    private var sendHelp: Text {
        model.selection.isEmpty ? Text("Choose files first, or drop them here") : Text("Send to \(peer.name)")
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
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
    }
}

struct StepRow: View {
    let step: SetupStep

    var body: some View {
        HStack(spacing: 8) {
            marker
                .frame(width: 14)
            Text(step.text)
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
                Spacer()
                Text(detail.isEmpty ? " " : detail)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            if let current = progress.currentPath.last, progress.bytesDone < progress.bytesTotal {
                Text(current)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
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
        VStack(spacing: 6) {
            Text(Format.pairingCode(code))
                .font(.system(size: 32, weight: .semibold, design: .rounded))
                .monospacedDigit()
            Text("Make sure this code matches the one on \(peerName).")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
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
