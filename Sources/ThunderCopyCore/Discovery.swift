import dnssd
import Foundation
import IOKit
import Network

/// A peer given by address instead of found with Bonjour.
public struct DirectPeer: Codable, Hashable, Sendable {
    public let name: String
    public let host: String
    public let port: UInt16

    public init(name: String, host: String, port: UInt16) {
        self.name = name
        self.host = host
        self.port = port
    }
}

/// Another Mac running ThunderCopy that this Mac can reach.
public struct Peer: Hashable, Identifiable {
    public let id: String
    public var name: String
    public var link: LinkKind
    /// nil until the peer's identity is known from its advertisement.
    public var fingerprint: String?
    /// Normalized hardware form factor advertised over Bonjour (e.g. "macbook", "macmini", "macstudio").
    public var deviceModel: String?
    public let endpoint: NWEndpoint
    /// Connections are pinned to the interface the peer was found on.
    public let interface: NWInterface?

    public init(id: String, name: String, link: LinkKind, fingerprint: String?, endpoint: NWEndpoint, interface: NWInterface?,
                deviceModel: String? = nil) {
        self.id = id
        self.name = name
        self.link = link
        self.fingerprint = fingerprint
        self.deviceModel = deviceModel
        self.endpoint = endpoint
        self.interface = interface
    }

    public static func == (lhs: Peer, rhs: Peer) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name && lhs.link == rhs.link
            && lhs.fingerprint == rhs.fingerprint && lhs.deviceModel == rhs.deviceModel
            && lhs.interface == rhs.interface
    }

    public func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// Advertises this Mac, browses for others, and hands incoming connections to its owner.
public final class Discovery: @unchecked Sendable {
    public enum Problem: Hashable, Sendable {
        case localNetworkDenied
        case listenerFailed(String)
    }

    public struct Configuration {
        public var deviceName: String
        public var fingerprint: String
        public var port: UInt16?
        public var restrictToLoopback = false
        public var advertise = true
        public var directPeers: [DirectPeer] = []

        public init(deviceName: String, fingerprint: String, port: UInt16? = nil) {
            self.deviceName = deviceName
            self.fingerprint = fingerprint
            self.port = port
        }
    }

    public static let serviceType = "_thundercopy._tcp"

    public var onIncoming: ((NWConnection) -> Void)?
    public var onPeersChanged: (([Peer]) -> Void)?
    public var onProblem: ((Problem) -> Void)?
    /// Browsing works again after a problem was reported.
    public var onRecovered: (() -> Void)?
    public private(set) var port: UInt16 = 0

    private let configuration: Configuration
    private let linkMonitor: LinkMonitor
    private let queue = DispatchQueue(label: "app.thundercopy.discovery")
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var bonjourPeers: [Peer] = []
    private let directPeers: [Peer]
    private var stopped = false

    public init(configuration: Configuration, linkMonitor: LinkMonitor) {
        self.configuration = configuration
        self.linkMonitor = linkMonitor
        directPeers = configuration.directPeers.compactMap { direct in
            guard let port = NWEndpoint.Port(rawValue: direct.port) else { return nil }
            return Peer(id: "direct:\(direct.host):\(direct.port)", name: direct.name, link: .other, fingerprint: nil,
                        endpoint: .hostPort(host: NWEndpoint.Host(direct.host), port: port), interface: nil)
        }
    }

    public var peers: [Peer] { queue.sync { bonjourPeers + directPeers } }

    public func start() throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        if configuration.restrictToLoopback {
            parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host("127.0.0.1"), port: .any)
        } else {
            // Lets two Macs on different Wi-Fi networks, or none, still find each other.
            parameters.includePeerToPeer = true
        }

        let requested = configuration.port.flatMap { NWEndpoint.Port(rawValue: $0) } ?? .any
        let listener = try NWListener(using: parameters, on: requested)
        if configuration.advertise && !configuration.restrictToLoopback {
            var fields = ["id": configuration.fingerprint, "v": "1", "name": configuration.deviceName]
            if let model = Self.localDeviceClass() { fields["m"] = model }
            listener.service = NWListener.Service(name: configuration.deviceName, type: Self.serviceType, domain: nil,
                                                  txtRecord: Self.txtData(fields))
        }
        listener.newConnectionHandler = { [weak self] connection in self?.onIncoming?(connection) }
        listener.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state { self?.onProblem?(.listenerFailed(error.localizedDescription)) }
        }
        listener.start(queue: queue)
        self.listener = listener

        if configuration.advertise && !configuration.restrictToLoopback { startBrowser() }
        // Peers given by address are known before anything is browsed.
        queue.async { [weak self] in self?.announce() }
    }

    public func stop() {
        queue.sync {
            stopped = true
            listener?.cancel()
            browser?.cancel()
            listener = nil
            browser = nil
        }
    }

    private func startBrowser() {
        guard !stopped else { return }
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: Self.serviceType, domain: nil), using: parameters)
        browser.browseResultsChangedHandler = { [weak self] results, _ in self?.merge(results) }
        browser.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed(let error), .waiting(let error): self?.browserFailed(error)
            // Permission can be granted at any time; stop showing the problem once it was.
            case .ready: self?.onRecovered?()
            default: break
            }
        }
        browser.start(queue: queue)
        self.browser = browser
    }

    private func browserFailed(_ error: NWError) {
        if case .dns(let code) = error, code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied) {
            onProblem?(.localNetworkDenied)
        }
        // Access may be granted any time, so keep looking.
        browser = nil
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in self?.startBrowser() }
    }

    private func merge(_ results: Set<NWBrowser.Result>) {
        var peers: [Peer] = []
        for result in results {
            guard case .service(let name, let type, let domain, _) = result.endpoint else { continue }

            var fingerprint: String?
            var deviceModel: String?
            if case .bonjour(let txt) = result.metadata {
                let fields = Self.parseTXT(txt.data)
                fingerprint = fields["id"]
                deviceModel = fields["m"]
            }
            // Our own advertisement comes back as a result; never offer to send to ourselves.
            if fingerprint == configuration.fingerprint { continue }

            let interface = result.interfaces.first { linkMonitor.isThunderbolt($0.name) } ?? result.interfaces.first
            let link = interface.map { linkMonitor.kind(of: $0) } ?? .other
            let endpoint = NWEndpoint.service(name: name, type: type, domain: domain, interface: interface)
            peers.append(Peer(id: "bonjour:\(fingerprint ?? type + "/" + name)", name: name, link: link,
                              fingerprint: fingerprint, endpoint: endpoint, interface: interface, deviceModel: deviceModel))
        }

        // A Mac visible on several links appears once, on its fastest one.
        var best: [String: Peer] = [:]
        for peer in peers.sorted(by: { $0.link == .thunderbolt && $1.link != .thunderbolt }) {
            if let existing = best[peer.id], existing.link == .thunderbolt { continue }
            best[peer.id] = peer
        }
        bonjourPeers = best.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        announce()
    }

    private func announce() {
        onPeersChanged?(bonjourPeers + directPeers)
    }

    // MARK: Hardware form factor

    /// Identifies this Mac's form factor ("macbook", "macmini", "macstudio", "imac", "macpro")
    /// so nearby Macs can render the matching SF Symbol.
    public static func localDeviceClass() -> String? {
        if let product = deviceTreeProductName(), let normalized = normalizeDeviceClass(product) {
            return normalized
        }
        if let model = sysctlHardwareModel(), let normalized = normalizeDeviceClass(model) {
            return normalized
        }
        return nil
    }

    static func normalizeDeviceClass(_ raw: String) -> String? {
        let lower = raw.lowercased()
        if lower.contains("mac studio") || lower.contains("macstudio") { return "macstudio" }
        if lower.contains("mac mini") || lower.contains("macmini") { return "macmini" }
        if lower.contains("mac pro") || lower.contains("macpro") { return "macpro" }
        if lower.contains("imac") { return "imac" }
        if lower.contains("macbook") { return "macbook" }
        return nil
    }

    private static func deviceTreeProductName() -> String? {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
        guard entry != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(entry) }
        guard let raw = IORegistryEntryCreateCFProperty(entry, "product-name" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }
        if let text = raw as? String { return text }
        if let data = raw as? Data {
            return String(decoding: data.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        return nil
    }

    private static func sysctlHardwareModel() -> String? {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }

    // MARK: DNS-TXT record (each entry is a length byte followed by "key=value")

    static func txtData(_ fields: [String: String]) -> Data {
        var data = Data()
        for (key, value) in fields.sorted(by: { $0.key < $1.key }) {
            let entry = Array("\(key)=\(value)".utf8)
            guard !entry.isEmpty, entry.count <= 255 else { continue }
            data.append(UInt8(entry.count))
            data.append(contentsOf: entry)
        }
        return data
    }

    static func parseTXT(_ data: Data) -> [String: String] {
        var fields: [String: String] = [:]
        var index = data.startIndex
        while index < data.endIndex {
            let length = Int(data[index])
            index = data.index(after: index)
            guard length > 0, data.distance(from: index, to: data.endIndex) >= length else { break }
            let entry = data[index..<data.index(index, offsetBy: length)]
            index = data.index(index, offsetBy: length)
            let text = String(decoding: entry, as: UTF8.self)
            if let equals = text.firstIndex(of: "=") {
                fields[String(text[..<equals])] = String(text[text.index(after: equals)...])
            }
        }
        return fields
    }
}
