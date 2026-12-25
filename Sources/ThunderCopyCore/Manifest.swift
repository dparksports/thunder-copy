import CryptoKit
import Darwin
import Foundation

/// One thing the user chose to send: a file, a folder, or a link.
public struct SelectionItem: Hashable, Sendable, Identifiable {
    public let id: UUID
    public let url: URL
    public let isDirectory: Bool

    public init(url: URL) {
        self.id = UUID()
        self.url = url
        self.isDirectory = (try? FileIO.stat(url.path)).map { FileIO.kind(of: $0) == .directory } ?? false
    }

    public var name: String { url.lastPathComponent }
}

/// Everything a send needs, built once when the user picks items so the
/// summary can be shown and retries can reuse it.
public struct TransferManifest: Sendable {
    public let transferID: String
    /// Parents come before their children; siblings are sorted by name.
    public let items: [ManifestItem]
    /// Item id to its location on this Mac.
    public let sources: [Int: URL]
    public let info: TransferInfo
    public let digest: Data

    public var offer: Offer {
        Offer(protocolVersion: Handshake.protocolVersion, transferID: transferID, items: items, info: info, manifestDigest: digest)
    }
}

public enum ManifestBuilder {
    public static let chunkSize = 4 * 1024 * 1024

    public static func build(_ urls: [URL]) throws -> TransferManifest {
        guard !urls.isEmpty else { throw TransferError.nothingSelected }

        struct Entry {
            var path: [String]
            var kind: ItemKind
            var size: UInt64
            var modifiedNs: Int64
            var source: URL
        }

        var entries: [Entry] = []
        var usedNames: [String: Int] = [:]
        for url in urls {
            let status = try FileIO.stat(url.path)
            guard let kind = FileIO.kind(of: status) else { throw TransferError.unreadable(url.lastPathComponent) }

            // Two selected items can share a name ("report.pdf" from two folders).
            var name = url.lastPathComponent
            if let count = usedNames[name] {
                usedNames[name] = count + 1
                name = FileIO.keepBothName(base: name, number: count + 1)
            } else {
                usedNames[name] = 1
            }

            let root = standardized(url.path)
            entries.append(Entry(path: [name], kind: kind, size: kind == .file ? UInt64(max(0, status.st_size)) : 0,
                                 modifiedNs: FileIO.nanoseconds(status.st_mtimespec), source: url))
            guard kind == .directory else { continue }

            let fm = FileManager.default
            guard let children = fm.enumerator(at: url, includingPropertiesForKeys: nil, options: []) else {
                throw TransferError.unreadable(url.lastPathComponent)
            }
            for case let child as URL in children {
                let childPath = standardized(child.path)
                // A file that vanishes or can't be inspected while the list is built is skipped, not fatal.
                guard let childStatus = try? FileIO.stat(childPath), let childKind = FileIO.kind(of: childStatus) else {
                    continue
                }
                let parts = childPath.count > root.count ? String(childPath.dropFirst(root.count + 1)).split(separator: "/", omittingEmptySubsequences: false).map(String.init) : []
                entries.append(Entry(path: [name] + parts, kind: childKind,
                                     size: childKind == .file ? UInt64(max(0, childStatus.st_size)) : 0,
                                     modifiedNs: FileIO.nanoseconds(childStatus.st_mtimespec), source: child))
            }
        }

        entries.sort { $0.path.lexicographicallyPrecedes($1.path) }

        var items: [ManifestItem] = []
        var sources: [Int: URL] = [:]
        var info = TransferInfo()
        for (index, entry) in entries.enumerated() {
            items.append(ManifestItem(id: index, path: entry.path, kind: entry.kind, size: entry.size, modifiedNs: entry.modifiedNs))
            sources[index] = entry.source
            switch entry.kind {
            case .file: info.files += 1; info.bytes += entry.size
            case .directory: info.folders += 1
            case .symbolicLink: info.links += 1
            }
        }
        guard !items.isEmpty else { throw TransferError.nothingSelected }
        return TransferManifest(transferID: UUID().uuidString, items: items, sources: sources, info: info, digest: digest(of: items))
    }

    /// Content identity of a selection: what the receiver matches a retry against.
    public static func digest(of items: [ManifestItem]) -> Data {
        var text = ""
        for item in items {
            text += "\(item.kind.rawValue)\t\(item.size)\t\(item.modifiedNs)\t\(item.path.joined(separator: "/"))\n"
        }
        return Data(SHA256.hash(data: Data(text.utf8)))
    }

    /// Components of `url` below `root`, or nil when `url` isn't inside it.
    public static func components(of url: URL, below root: URL) -> [String]? {
        let child = standardized(url.path)
        let parent = standardized(root.path)
        guard child.count > parent.count + 1, child.hasPrefix(parent + "/") else { return nil }
        return child.dropFirst(parent.count + 1).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    }

    private static func standardized(_ path: String) -> String {
        (path as NSString).standardizingPath
    }
}
