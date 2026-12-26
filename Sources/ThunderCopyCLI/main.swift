import Foundation
import Network
import ThunderCopyCore

/// Command-line interface over ThunderCopyCore: the same engine the app uses.
@main
struct ThunderCopyCLI {

    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        do {
            try await run(arguments)
        } catch {
            fputs("thundercopy: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    static func run(_ arguments: [String]) async throws {
        let parser = Arguments(arguments)
        guard let command = parser.positionals.first else {
            print(usage)
            return
        }
        // The command word is consumed; its operands and every flag go to the subcommand.
        var rest = parser.positionals
        rest.removeFirst()
        rest += arguments.filter { $0.hasPrefix("--") }
        let options = Arguments(rest)
        switch command {
        case "status": try await status()
        case "list": try await list(options)
        case "send": try await send(options)
        case "receive": try await receive(options)
        case "unpair": try unpair(options)
        case "help", "--help", "-h": print(usage)
        default:
            fputs("unknown command: \(command)\n\n\(usage)", stderr)
            exit(2)
        }
    }

    static let usage = """
    ThunderCopy — files between nearby Macs, Thunderbolt-first

    USAGE:
      thundercopy send <file|folder...> --to NAME [--timeout S] [--no-encrypt]
      thundercopy send <file|folder...> --host IP:PORT [--no-encrypt]
      thundercopy receive [--dir PATH] [--port N] [--name NAME] [--yes] [--allow-unencrypted]
      thundercopy list [--timeout S]
      thundercopy status
      thundercopy unpair <name-or-fingerprint> | --all

    First contact shows a six-digit code on both Macs; type it to pair.
    """

    // MARK: Arguments

    struct Arguments {
        var flags: [String: String] = [:]
        var positionals: [String] = []

        init(_ argv: [String]) {
            var index = 0
            while index < argv.count {
                let token = argv[index]
                if token.hasPrefix("--") {
                    let key = String(token.dropFirst(2))
                    if let equals = key.firstIndex(of: "=") {
                        flags[String(key[..<equals])] = String(key[key.index(after: equals)...])
                        index += 1
                    } else if index + 1 < argv.count, !argv[index + 1].hasPrefix("--") {
                        flags[key] = argv[index + 1]
                        index += 2
                    } else {
                        flags[key] = "true"
                        index += 1
                    }
                } else {
                    positionals.append(token)
                    index += 1
                }
            }
        }

        func has(_ key: String) -> Bool { flags[key] != nil }
        func value(_ key: String) -> String? { flags[key] }
        func integer(_ key: String) -> Int? { flags[key].flatMap(Int.init) }
    }

    static let defaultDataDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ThunderCopy", isDirectory: true)
    static let defaultDestination = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ThunderCopy", isDirectory: true)
    static var deviceName: String { Host.current().localizedName ?? ProcessInfo.processInfo.hostName }

    /// A coordinator configured from the command line. `--host` adds a peer
    /// given by address, for networks where Bonjour is filtered.
    static func coordinator(_ arguments: Arguments) throws -> Coordinator {
        var configuration = Coordinator.Configuration(dataDirectory: defaultDataDirectory,
                                                      deviceName: arguments.value("name") ?? deviceName,
                                                      listenPort: arguments.integer("port").flatMap { UInt16($0) })
        configuration.defaultDestination = defaultDestination
        if let host = arguments.value("host") {
            let parts = host.split(separator: ":")
            guard parts.count == 2, let address = parts.first, let port = UInt16(parts[1]) else {
                throw TransferError.connectionFailed("--host wants an IP:PORT pair")
            }
            configuration.directPeers = [DirectPeer(name: host, host: String(address), port: port)]
        }
        return try Coordinator(configuration: configuration)
    }

    // MARK: Commands

    static func status() async throws {
        let coordinator = try Coordinator(configuration: .init(dataDirectory: defaultDataDirectory, deviceName: deviceName))
        coordinator.linkMonitor.refresh()
        let link = coordinator.linkMonitor.snapshot
        print("device:       \(deviceName)")
        print("fingerprint:  \(coordinator.identity.fingerprint)")
        if link.thunderboltInterfaces.isEmpty {
            print("thunderbolt:  no ports found")
        } else {
            print("thunderbolt:  \(link.thunderboltInterfaces.joined(separator: ", "))\(link.cableConnected ? " (link up)" : " (no cable)")")
        }
        switch (link.networkAvailable, link.localNetworkDenied) {
        case (true, _): print("network:      available")
        case (false, true): print("network:      blocked — allow ThunderCopy in System Settings → Privacy & Security → Local Network")
        case (false, false): print("network:      unavailable")
        }
        let peers = coordinator.trustStore.all()
        print("trusted Macs: \(peers.isEmpty ? "none yet — the first transfer pairs" : "")")
        for peer in peers {
            print("  \(peer.name)  \(peer.fingerprint)")
        }
    }

    static func list(_ arguments: Arguments) async throws {
        let seconds = TimeInterval(arguments.integer("timeout") ?? 6)
        let coordinator = try coordinator(arguments)
        try coordinator.start()
        print("looking for nearby Macs for \(Int(seconds))s…")
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        let peers = coordinator.peers
        coordinator.stop()
        if peers.isEmpty {
            print("none found — is ThunderCopy running on the other Mac?")
            return
        }
        for peer in peers {
            let identity = peer.fingerprint.map { " · \($0)" } ?? ""
            print("  \(peer.name)  [\(peer.link.label)\(identity)]")
        }
    }

    static func send(_ arguments: Arguments) async throws {
        guard !arguments.positionals.isEmpty else { throw TransferError.nothingSelected }
        let urls = try arguments.positionals.map { path -> URL in
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
                throw TransferError.unreadable((path as NSString).lastPathComponent)
            }
            return URL(fileURLWithPath: path)
        }

        let coordinator = try coordinator(arguments)
        try coordinator.start()
        defer { coordinator.stop() }

        let peer: Peer
        if arguments.has("host") {
            guard let direct = coordinator.peers.first(where: { $0.id.hasPrefix("direct:") }) else {
                throw TransferError.connectionFailed("couldn't reach \(arguments.value("host") ?? "")")
            }
            peer = direct
        } else if let name = arguments.value("to") {
            let timeout = TimeInterval(arguments.integer("timeout") ?? 15)
            let deadline = uptime() + timeout
            var found: Peer?
            while found == nil, uptime() < deadline {
                found = coordinator.peers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
                if found == nil { try await Task.sleep(nanoseconds: 200_000_000) }
            }
            guard let discovered = found else { throw TransferError.timedOut("finding \(name)") }
            peer = discovered
        } else {
            throw TransferError.connectionFailed("name the recipient with --to NAME or --host IP:PORT")
        }

        let unencrypted = arguments.has("no-encrypt")
        let manifest = try ManifestBuilder.build(urls)
        let total = ByteCountFormatter.string(fromByteCount: Int64(bitPattern: manifest.info.bytes), countStyle: .file)
        print("sending \(manifest.info.itemCount) item(s), \(total), to \(peer.name)\(unencrypted ? " (unencrypted if wired & allowed, SHA-256 verified)" : "")…")

        let reporter = ProgressTracker()
        reporter.observe { snapshot in
            let done = ByteCountFormatter.string(fromByteCount: Int64(bitPattern: snapshot.bytesDone), countStyle: .file)
            print("\r  \(done) / \(total) (\(Int(snapshot.fraction * 100))%)   ", terminator: "")
            fflush(stdout)
        }
        let completion = try await coordinator.send(manifest, to: peer, reporter: reporter, unencrypted: unencrypted)
        print("\r\(String(repeating: " ", count: 60))\r")

        var failures = 0
        for result in completion.results.sorted(by: { $0.id < $1.id }) {
            switch result.outcome {
            case .saved(let path): print("  saved: \(path.joined(separator: "/"))")
            case .failed(let reason): failures += 1; print("  FAILED: \(reason)")
            }
        }
        if failures > 0 {
            print("\(failures) item(s) didn't arrive.")
            exit(1)
        }
    }

    static func receive(_ arguments: Arguments) async throws {
        let coordinator = try coordinator(arguments)
        let destination = arguments.value("dir").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } ?? defaultDestination
        let unattended = arguments.has("yes")
        let allowUnencrypted = arguments.has("allow-unencrypted")

        coordinator.consent = { offer in
            let size = ByteCountFormatter.string(fromByteCount: Int64(bitPattern: offer.info.bytes), countStyle: .file)
            let modeNote = (offer.requestsUnencrypted && allowUnencrypted) ? " [unencrypted wired, SHA-256 verified]" : ""
            let summary = "\(offer.peer.name) wants to send \(offer.info.itemCount) item(s), \(size)\(modeNote)"
            if unattended {
                print("\(summary) — accepting")
                return .accept(destination: destination, allowUnencrypted: allowUnencrypted)
            }
            print("\n\(summary):")
            if let code = offer.pairingCode {
                print("  pairing code: \(code)   (make sure \(offer.peer.name) shows the same)")
            }
            print("accept? [Y/n] ", terminator: "")
            guard let answer = readLine()?.lowercased() else { return .decline(.noAnswer) }
            return answer.isEmpty || answer == "y" || answer == "yes"
                ? .accept(destination: destination, allowUnencrypted: allowUnencrypted)
                : .decline(.byUser)
        }
        coordinator.onReceiveFinished = { _, outcome in
            switch outcome {
            case .completed(let completion):
                print("received:")
                for result in completion.results.sorted(by: { $0.id < $1.id }) {
                    switch result.outcome {
                    case .saved(let path): print("  saved: \(path.joined(separator: "/"))")
                    case .failed(let reason): print("  FAILED: \(reason)")
                    }
                }
            case .interrupted:
                print("interrupted — the next attempt continues where this stopped")
            case .cancelled:
                print("cancelled")
            case .failed(let error, let canResume):
                print("failed: \(error.localizedDescription)\(canResume ? " — the next attempt continues where this stopped" : "")")
            }
        }

        try coordinator.start()
        print("receiving into \(destination.path) as \(arguments.value("name") ?? deviceName) — Ctrl-C to stop")
        while true {
            try await Task.sleep(nanoseconds: 3_600_000_000_000)
        }
    }

    static func unpair(_ arguments: Arguments) throws {
        let coordinator = try Coordinator(configuration: .init(dataDirectory: defaultDataDirectory, deviceName: deviceName))
        if arguments.has("all") {
            for peer in coordinator.trustStore.all() {
                coordinator.trustStore.forget(fingerprint: peer.fingerprint)
            }
            print("forgot all trusted Macs")
            return
        }
        guard let target = arguments.positionals.first else {
            print("usage: thundercopy unpair <name-or-fingerprint> | --all")
            return
        }
        guard let match = coordinator.trustStore.all().first(where: {
            $0.fingerprint == target || $0.name.caseInsensitiveCompare(target) == .orderedSame
        }) else {
            print("no trusted Mac matches “\(target)”")
            return
        }
        coordinator.trustStore.forget(fingerprint: match.fingerprint)
        print("forgot \(match.name) (\(match.fingerprint))")
    }
}
