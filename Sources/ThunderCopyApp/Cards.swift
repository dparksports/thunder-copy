import SwiftUI
import ThunderCopyCore

/// One send, from the click on Send to the result.
struct OutgoingCard: View {
    @Environment(AppModel.self) private var model
    let transfer: OutgoingTransfer

    private var activeLink: LinkKind? {
        if case .sending(let link, _) = transfer.stage { return link }
        return nil
    }

    private var isUnencrypted: Bool {
        if case .sending(_, let unencrypted) = transfer.stage { return unencrypted }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(transfer.headline)
                    .font(.headline)
                if let link = activeLink {
                    LinkBadge(link: link)
                }
                if isUnencrypted {
                    UnencryptedBadge()
                }
                Spacer()
                if !transfer.itemsDescription.isEmpty {
                    Text(transfer.itemsDescription)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            content
            if !buttons.actions.isEmpty { buttons }
        }
        .card()
    }

    @ViewBuilder private var content: some View {
        switch transfer.stage {
        case .preparing, .connecting:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("This takes a moment.").foregroundStyle(.secondary)
            }
            .font(.callout)
        case .waitingForAcceptance(let code, let peerName):
            if let code {
                PairingCode(code: code, peerName: peerName)
            } else {
                Text("They need to click Accept on \(peerName).")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        case .sending:
            ProgressBlock(progress: transfer.progress, bytesPerSecond: transfer.bytesPerSecond,
                          secondsRemaining: transfer.secondsRemaining)
        case .sent:
            ResultMark(kind: .success, text: "\(transfer.itemsDescription) are now on \(transfer.peer.name).")
        case .failed(let problem):
            ResultMark(kind: .failure, text: problem.explanation.isEmpty ? problem.title : problem.explanation)
        case .cancelled:
            EmptyView()
        }
    }

    private var buttons: CardButtons {
        switch transfer.stage {
        case .preparing, .connecting:
            return CardButtons(actions: [])
        case .waitingForAcceptance, .sending:
            return CardButtons(actions: [.secondary("Cancel") { model.cancelSending() }])
        case .sent:
            return CardButtons(actions: [.primary("Done") { model.dismissOutgoing() }])
        case .failed(let problem):
            let done: CardButtons.Action = .secondary("Done") { model.dismissOutgoing() }
            return problem.canRetry
                ? CardButtons(actions: [done, .primary("Try Again") { model.retrySend() }])
                : CardButtons(actions: [done])
        case .cancelled:
            let done: CardButtons.Action = .secondary("Done") { model.dismissOutgoing() }
            return transfer.userCancelled
                ? CardButtons(actions: [done])
                : CardButtons(actions: [done, .primary("Try Again") { model.retrySend() }])
        }
    }
}

/// One incoming transfer, from Accept to the files being in place.
struct IncomingCard: View {
    @Environment(AppModel.self) private var model
    let transfer: IncomingTransfer

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(transfer.headline)
                    .font(.headline)
                if transfer.isUnencrypted {
                    UnencryptedBadge()
                }
                Spacer()
                Text(Format.items(transfer.info))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            content
            if !buttons.actions.isEmpty { buttons }
        }
        .card()
    }

    @ViewBuilder private var content: some View {
        switch transfer.stage {
        case .receiving:
            ProgressBlock(progress: transfer.progress, bytesPerSecond: transfer.bytesPerSecond,
                          secondsRemaining: transfer.secondsRemaining)
            if transfer.isResume {
                Text("Continuing from where an earlier transfer stopped.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .received:
            ResultMark(kind: .success, text: "Saved to \(Format.abbreviatedPath(transfer.destination))")
        case .interrupted:
            ResultMark(kind: .failure,
                       text: "The other Mac went away. It can try again and ThunderCopy continues from where it stopped.")
        case .cancelled(let byUser):
            ResultMark(kind: .neutral, text: byUser ? "Nothing was kept." : "Stopped on the other Mac. Nothing was kept.")
        case .failed(let problem, let canResume):
            ResultMark(kind: .failure, text: problem.explanation.isEmpty ? problem.title : problem.explanation)
            if canResume {
                Text("When the other Mac tries again, ThunderCopy continues from where it stopped.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var buttons: CardButtons {
        switch transfer.stage {
        case .receiving:
            return CardButtons(actions: [.secondary("Cancel") { model.cancelReceiving() }])
        case .received:
            return CardButtons(actions: [
                .secondary("Done") { model.dismissIncoming() },
                .primary("Show in Finder") { model.onReveal?(transfer.revealURL) },
            ])
        case .interrupted, .cancelled, .failed:
            return CardButtons(actions: [.primary("Done") { model.dismissIncoming() }])
        }
    }
}
