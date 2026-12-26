import Foundation

/// Sizes, speeds and durations, in the words Finder and the system use.
public enum Format {
    private static let byteCounter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file          // decimal units, the way Finder counts
        formatter.isAdaptive = true
        return formatter
    }()

    public static func bytes(_ count: UInt64) -> String {
        count < 1000 ? "\(count) bytes" : byteCounter.string(fromByteCount: Int64(clamping: count))
    }

    public static func speed(_ bytesPerSecond: Double?) -> String {
        guard let bytesPerSecond, bytesPerSecond.isFinite, bytesPerSecond >= 999 else { return "" }
        return byteCounter.string(fromByteCount: Int64(clamping: Int64(min(bytesPerSecond, 1e15)))) + "/s"
    }

    /// "About 20 seconds remaining", "About 3 minutes remaining", "About 2 hours remaining".
    public static func timeRemaining(_ seconds: TimeInterval?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "" }
        if seconds < 2 { return "Finishing…" }
        if seconds < 60 { return "About \(Int(seconds.rounded())) seconds remaining" }
        let minutes = Int((seconds / 60).rounded())
        if minutes == 1 { return "About a minute remaining" }
        if minutes < 60 { return "About \(minutes) minutes remaining" }
        let hours = Int((seconds / 3600).rounded())
        return hours == 1 ? "About an hour remaining" : "About \(hours) hours remaining"
    }

    /// "3 files and 2 folders", "1 folder", "12 files".
    public static func items(_ info: TransferInfo) -> String {
        let files = info.files + info.links
        var parts: [String] = []
        if info.folders > 0 { parts.append(info.folders == 1 ? "1 folder" : "\(info.folders) folders") }
        if files > 0 { parts.append(files == 1 ? "1 file" : "\(files) files") }
        return parts.joined(separator: " and ")
    }

    /// "294 816", read the way it's spoken.
    public static func pairingCode(_ code: String) -> String {
        let digits = code.filter(\.isNumber)
        return digits.count == 6 ? "\(digits.prefix(3)) \(digits.suffix(3))" : code
    }

    public static func abbreviatedPath(_ url: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = (url.path as NSString).standardizingPath
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    /// "Photos", "Photos and Notes", "Photos, Notes and 2 more".
    public static func list(_ names: [String], limit: Int = 3) -> String {
        let shown = names.prefix(limit)
        let rest = names.count - shown.count
        switch (shown.count, rest) {
        case (0, _): return "Nothing"
        case (1, 0): return shown[0]
        case (2, 0): return "\(shown[0]) and \(shown[1])"
        case (let count, 0): return shown.dropLast().joined(separator: ", ") + ", and " + shown[count - 1]
        default: return shown.joined(separator: ", ") + " and \(rest) more"
        }
    }

    /// "Dailies" from a relative path, shown the way Finder would.
    public static func name(_ path: [String]) -> String {
        path.last ?? ""
    }

    /// Hardware-accurate SF Symbol name for a Mac, matching AirDrop and Finder's sidebar.
    public static func deviceSymbol(model: String?, name: String) -> String {
        let candidates = [model, name].compactMap { $0?.lowercased() }
        for text in candidates {
            if text.contains("mac studio") || text.contains("macstudio") { return "macstudio" }
            if text.contains("mac mini") || text.contains("macmini") { return "macmini" }
            if text.contains("mac pro") || text.contains("macpro") { return "macpro.gen3" }
            if text.contains("imac") { return "desktopcomputer" }
            if text.contains("macbook") { return "macbook" }
        }
        return "laptopcomputer"
    }
}

/// A failure in words a person can act on.
public struct TransferProblem: Hashable, Sendable {
    public let title: String
    public let explanation: String
    public let canRetry: Bool

    public init(title: String, explanation: String, canRetry: Bool) {
        self.title = title
        self.explanation = explanation
        self.canRetry = canRetry
    }
}

extension TransferError {
    public var presentation: TransferProblem {
        switch self {
        case .timedOut:
            return TransferProblem(title: "The other Mac didn't answer in time.",
                                   explanation: "Check that ThunderCopy is open on the other Mac, then try again.", canRetry: true)
        case .connectionFailed:
            return TransferProblem(title: "The connection to the other Mac was lost.",
                                   explanation: "If a cable connects the Macs, unplug it and plug it back in. Then try again: ThunderCopy continues from where it stopped.",
                                   canRetry: true)
        case .peerDeclined(let reason):
            switch reason {
            case .byUser:
                return TransferProblem(title: "The files were declined on the other Mac.",
                                        explanation: "Ask the person at that Mac to click Accept, then try again.", canRetry: false)
            case .busy:
                return TransferProblem(title: "The other Mac is busy with another transfer.",
                                        explanation: "Wait for that transfer to finish, then try again.", canRetry: true)
            case .noAnswer:
                return TransferProblem(title: "Nobody answered on the other Mac.",
                                        explanation: "Someone there needs to click Accept within two minutes.", canRetry: true)
            case .notEnoughSpace:
                return TransferProblem(title: "The other Mac doesn't have enough free space.",
                                        explanation: "Free up space on that Mac, then try again.", canRetry: true)
            case .cantWrite:
                return TransferProblem(title: "The other Mac couldn't save the files.",
                                        explanation: "Ask them to choose a different folder in ThunderCopy, then try again.", canRetry: true)
            case .incompatibleVersion, .invalid:
                return TransferProblem(title: "The other Mac has a different version of ThunderCopy.",
                                        explanation: "Install the same version on both Macs, then try again.", canRetry: false)
            }
        case .cancelledByPeer(let reason):
            switch reason {
            case .byUser:
                return TransferProblem(title: "The transfer was stopped on the other Mac.",
                                        explanation: "You can try again whenever they're ready.", canRetry: true)
            case .diskFull:
                return TransferProblem(title: "The other Mac ran out of free space.",
                                        explanation: "Free up space there, then try again. ThunderCopy continues from where it stopped.", canRetry: true)
            case .permissionDenied:
                return TransferProblem(title: "The other Mac couldn't save the files.",
                                        explanation: "Ask them to choose a different folder in ThunderCopy, then try again.", canRetry: true)
            case .fileChanged:
                return TransferProblem(title: "The transfer was interrupted.", explanation: "You can try again.", canRetry: true)
            case .internalError:
                return TransferProblem(title: "The transfer was interrupted on the other Mac.",
                                        explanation: "Try again. If it keeps happening, restart ThunderCopy on that Mac.", canRetry: true)
            }
        case .incompatibleVersion:
            return TransferProblem(title: "The other Mac has a different version of ThunderCopy.",
                                   explanation: "Install the same version on both Macs, then try again.", canRetry: false)
        case .handshakeFailed:
            return TransferProblem(title: "A secure connection couldn't be established.",
                                   explanation: "Make sure both Macs run the same version of ThunderCopy, then try again.", canRetry: true)
        case .identityMismatch:
            return TransferProblem(title: "The other Mac isn't the Mac it used to be.",
                                   explanation: "Its identity changed since you paired. Remove it from Trusted Macs in Settings, then pair again.", canRetry: false)
        case .busy:
            return TransferProblem(title: "A transfer is already in progress.",
                                   explanation: "Wait for it to finish, then try again.", canRetry: true)
        case .protocolError:
            return TransferProblem(title: "The transfer couldn't be completed.",
                                   explanation: "Try again. If it keeps happening, restart ThunderCopy on both Macs.", canRetry: true)
        case .fileChanged(let name):
            return TransferProblem(title: "\(name) changed while it was being sent.",
                                   explanation: "Try again to send the current version.", canRetry: true)
        case .nothingSelected:
            return TransferProblem(title: "Nothing was selected to send.", explanation: "", canRetry: false)
        case .unreadable(let name):
            return TransferProblem(title: "\(name) couldn't be read.",
                                   explanation: "Check that this account can open it, then try again.", canRetry: false)
        case .writeFailed, .diskFull:
            return TransferProblem(title: "There isn't enough free space to finish.",
                                   explanation: "Free up space, then try again.", canRetry: true)
        case .permissionDenied:
            return TransferProblem(title: "ThunderCopy wasn't allowed to save the files.",
                                   explanation: "Allow access to the folder in System Settings → Privacy & Security, then try again.", canRetry: true)
        case .cancelled:
            return TransferProblem(title: "The transfer was cancelled.", explanation: "", canRetry: false)
        }
    }
}

extension LinkKind {
    /// How the link reads in a sentence: "Connected with a Thunderbolt cable.", "Connected over Wi‑Fi."
    public var connectionPhrase: String {
        switch self {
        case .thunderbolt: return "with a Thunderbolt cable"
        case .wifi: return "over Wi‑Fi"
        case .ethernet: return "over Ethernet"
        case .other: return "over the local network"
        }
    }
}

/// A button that opens the place where the person can fix something.
public struct ConnectionAction: Hashable, Sendable {
    public let title: String
    public let url: URL

    public init(title: String, url: URL) {
        self.title = title
        self.url = url
    }
}

/// The one line at the top of the window: what's going on, and what to do next.
public struct ConnectionPresentation: Hashable, Sendable {
    public enum Tone: Hashable, Sendable { case good, neutral, warning, critical }

    public let title: String
    public let detail: String
    public let tone: Tone
    public let symbol: String
    public let action: ConnectionAction?

    /// System Settings → Privacy & Security → Local Network.
    public static let localNetworkSettings = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_LocalNetwork")!

    public static func make(link: LinkSnapshot, peers: [Peer], problem: Discovery.Problem?, listening: Bool) -> ConnectionPresentation {
        if let problem {
            switch problem {
            case .localNetworkDenied:
                return ConnectionPresentation(title: "ThunderCopy can't look for other Macs.",
                                              detail: "Allow Local Network access and the other Macs appear here.",
                                              tone: .critical, symbol: "exclamationmark.octagon",
                                              action: ConnectionAction(title: "Open System Settings…", url: localNetworkSettings))
            case .listenerFailed:
                return ConnectionPresentation(title: "ThunderCopy couldn't start on this Mac.",
                                              detail: "Quit any other copy of ThunderCopy, then reopen it.",
                                              tone: .critical, symbol: "exclamationmark.octagon", action: nil)
            }
        }

        if !listening {
            return ConnectionPresentation(title: "Starting…", detail: "ThunderCopy is getting ready to find other Macs.",
                                          tone: .neutral, symbol: "hourglass", action: nil)
        }

        if let first = peers.first {
            let onCable = peers.contains { $0.link == .thunderbolt }
            return ConnectionPresentation(title: peers.count == 1 ? "\(first.name) is ready" : "\(peers.count) Macs are ready",
                                          detail: "Connected \(onCable ? LinkKind.thunderbolt.connectionPhrase : first.link.connectionPhrase).",
                                          tone: .good, symbol: "checkmark.circle.fill", action: nil)
        }

        if link.cableConnected {
            return ConnectionPresentation(title: "Cable connected.",
                                          detail: "Open ThunderCopy on the other Mac and it appears here.",
                                          tone: .neutral, symbol: "cable.connector", action: nil)
        }

        if link.localNetworkDenied {
            return ConnectionPresentation(title: "ThunderCopy can't look for other Macs.",
                                          detail: "Allow Local Network access and the other Macs appear here.",
                                          tone: .critical, symbol: "exclamationmark.octagon",
                                          action: ConnectionAction(title: "Open System Settings…", url: localNetworkSettings))
        }

        if link.hasThunderbolt {
            return ConnectionPresentation(title: "Looking for the other Mac…",
                                          detail: link.networkAvailable
                                              ? "For the fastest transfer, connect both Macs with a Thunderbolt or USB4 cable."
                                              : "Connect both Macs with a Thunderbolt or USB4 cable, or to the same Wi‑Fi network.",
                                          tone: .warning, symbol: "exclamationmark.triangle", action: nil)
        }

        return ConnectionPresentation(title: "Looking for other Macs on the network…",
                                      detail: "This Mac has no Thunderbolt ports, so transfers use Wi‑Fi or Ethernet.",
                                      tone: .neutral, symbol: "antenna.radiowaves.left.and.right", action: nil)
    }
}

/// One thing to do before the other Mac shows up, for the checklist under "Nearby Macs".
public struct SetupStep: Identifiable, Hashable, Sendable {
    public enum State: Hashable, Sendable { case done, waiting, needsAttention }

    public let id: String
    public let text: String
    public let state: State
    public let action: ConnectionAction?

    public init(id: String, text: String, state: State, action: ConnectionAction? = nil) {
        self.id = id
        self.text = text
        self.state = state
        self.action = action
    }

    /// Only the steps that still matter are listed: a Mac without Thunderbolt ports
    /// isn't told about cables, and a granted permission isn't mentioned.
    public static func make(link: LinkSnapshot, peers: [Peer], problem: Discovery.Problem?, listening: Bool) -> [SetupStep] {
        guard listening, peers.isEmpty else { return [] }
        var steps: [SetupStep] = []

        if link.hasThunderbolt {
            steps.append(SetupStep(id: "cable", text: "Connect the Macs with a Thunderbolt cable",
                                   state: link.cableConnected ? .done : .waiting))
        }

        let denied = link.localNetworkDenied || problem == .localNetworkDenied
        if denied {
            // Nothing else can be found until this is fixed, so nothing else is listed.
            return [SetupStep(id: "permission", text: "Allow ThunderCopy to find local devices", state: .needsAttention,
                              action: ConnectionAction(title: "Open System Settings…", url: ConnectionPresentation.localNetworkSettings))]
        }
        steps.append(SetupStep(id: "open", text: "Open ThunderCopy on the other Mac", state: .waiting))
        return steps
    }
}
