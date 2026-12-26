import CryptoKit
import Foundation

public enum ItemKind: String, Codable, Hashable, Sendable {
    case file
    case directory
    case symbolicLink
}

/// One file, folder or link as offered. Paths are relative to the destination
/// folder the receiving user chose.
public struct ManifestItem: Codable, Hashable, Sendable, Identifiable {
    public let id: Int
    public let path: [String]
    public let kind: ItemKind
    public let size: UInt64
    /// Nanoseconds since 1970.
    public let modifiedNs: Int64

    public var name: String { path.last ?? "" }

    public init(id: Int, path: [String], kind: ItemKind, size: UInt64, modifiedNs: Int64) {
        self.id = id
        self.path = path
        self.kind = kind
        self.size = size
        self.modifiedNs = modifiedNs
    }
}

public struct TransferInfo: Codable, Hashable, Sendable {
    public var files = 0
    public var folders = 0
    public var links = 0
    public var bytes: UInt64 = 0

    public var itemCount: Int { files + folders + links }

    public init(files: Int = 0, folders: Int = 0, links: Int = 0, bytes: UInt64 = 0) {
        self.files = files
        self.folders = folders
        self.links = links
        self.bytes = bytes
    }
}

/// First message of a transfer. `manifestDigest` identifies the content, so a
/// retry from the same Mac can pick up where an interrupted attempt stopped.
public struct Offer: Codable, Sendable {
    public let protocolVersion: Int
    public let transferID: String
    public let items: [ManifestItem]
    public let info: TransferInfo
    public let manifestDigest: Data
    public let unencrypted: Bool?

    public var wantsUnencrypted: Bool { unencrypted == true }

    public init(protocolVersion: Int, transferID: String, items: [ManifestItem], info: TransferInfo,
                manifestDigest: Data, unencrypted: Bool? = nil) {
        self.protocolVersion = protocolVersion
        self.transferID = transferID
        self.items = items
        self.info = info
        self.manifestDigest = manifestDigest
        self.unencrypted = unencrypted
    }

    public func withUnencrypted(_ value: Bool) -> Offer {
        Offer(protocolVersion: protocolVersion, transferID: transferID, items: items, info: info,
              manifestDigest: manifestDigest, unencrypted: value ? true : nil)
    }
}

public struct XattrRecord: Codable, Hashable, Sendable {
    public let name: String
    public let value: Data

    public init(name: String, value: Data) {
        self.name = name
        self.value = value
    }
}

/// Sent right before an item's data: everything needed to recreate it faithfully.
public struct ItemHeader: Codable, Sendable {
    public let id: Int
    public let kind: ItemKind
    public let size: UInt64
    /// Permission bits only (07777); ownership is never transferred.
    public let permissions: UInt16
    public let modifiedNs: Int64
    public let createdNs: Int64?
    public let symlinkTarget: String?
    public let xattrs: [XattrRecord]
}

public struct ItemDigest: Codable, Sendable {
    public let id: Int
    public let sha256: Data
}

public struct ItemFailure: Codable, Sendable {
    public let id: Int
    public let message: String
}

public struct ResumeOffset: Codable, Hashable, Sendable {
    public let id: Int
    public let done: UInt64
}

public struct Acceptance: Codable, Sendable {
    /// Bytes of each item already verified on disk.
    public let offsets: [ResumeOffset]
    /// Items already completed by an earlier attempt.
    public let completed: [Int]
    /// Both sides agreed to skip AES-GCM for bulk streaming over a wired link.
    public let unencrypted: Bool?

    public var isUnencrypted: Bool { unencrypted == true }

    public init(offsets: [ResumeOffset], completed: [Int], unencrypted: Bool? = nil) {
        self.offsets = offsets
        self.completed = completed
        self.unencrypted = unencrypted
    }

    public func withUnencrypted(_ value: Bool) -> Acceptance {
        Acceptance(offsets: offsets, completed: completed, unencrypted: value ? true : nil)
    }
}

public enum DeclineReason: String, Codable, Sendable {
    case byUser
    case busy
    case noAnswer
    case notEnoughSpace
    case cantWrite
    case incompatibleVersion
    case invalid

    public var userMessage: String {
        switch self {
        case .byUser: return "The transfer was declined on the other Mac."
        case .busy: return "The other Mac is already receiving a transfer. Try again in a moment."
        case .noAnswer: return "Nobody answered on the other Mac."
        case .notEnoughSpace: return "The other Mac doesn't have enough free space for these items."
        case .cantWrite: return "The other Mac couldn't save to its Downloads folder."
        case .incompatibleVersion: return "The other Mac is running a different version of ThunderCopy."
        case .invalid: return "The other Mac couldn't make sense of this transfer."
        }
    }
}

public enum CancelReason: String, Codable, Sendable {
    case byUser
    case diskFull
    case permissionDenied
    case fileChanged
    case internalError

    public var userMessage: String {
        switch self {
        case .byUser: return "The transfer was cancelled on the other Mac."
        case .diskFull: return "The other Mac ran out of free space."
        case .permissionDenied: return "The other Mac couldn't save the files where it tried to."
        case .fileChanged: return "A file changed on the other Mac while it was being received."
        case .internalError: return "The transfer was interrupted on the other Mac."
        }
    }
}

public struct CancelNotice: Codable, Sendable {
    public let reason: CancelReason
    public let detail: String?

    public init(reason: CancelReason, detail: String? = nil) {
        self.reason = reason
        self.detail = detail
    }
}

public enum ItemOutcome: Codable, Hashable, Sendable {
    /// `path` is relative to the destination folder.
    case saved(path: [String])
    case failed(String)
}

public struct ItemResult: Codable, Hashable, Sendable {
    public let id: Int
    public let outcome: ItemOutcome

    public init(id: Int, outcome: ItemOutcome) {
        self.id = id
        self.outcome = outcome
    }
}

public struct Completion: Codable, Sendable {
    public let results: [ItemResult]
}

/// Control messages, carried as JSON inside encrypted records.
public enum Message: Sendable {
    case offer(Offer)
    case accepted(Acceptance)
    case declined(DeclineReason)
    case begin
    case itemStart(ItemHeader)
    case itemEnd(ItemDigest)
    case itemFailed(ItemFailure)
    case finish
    case cancel(CancelNotice)
    case itemResult(ItemResult)
    case complete(Completion)
}

extension Message: Codable {
    private enum CodingKeys: String, CodingKey { case t, v }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .t)
        func value<T: Decodable>(_ type: T.Type) throws -> T { try container.decode(T.self, forKey: .v) }
        switch type {
        case "offer": self = .offer(try value(Offer.self))
        case "accepted": self = .accepted(try value(Acceptance.self))
        case "declined": self = .declined(try value(DeclineReason.self))
        case "begin": self = .begin
        case "itemStart": self = .itemStart(try value(ItemHeader.self))
        case "itemEnd": self = .itemEnd(try value(ItemDigest.self))
        case "itemFailed": self = .itemFailed(try value(ItemFailure.self))
        case "finish": self = .finish
        case "cancel": self = .cancel(try value(CancelNotice.self))
        case "itemResult": self = .itemResult(try value(ItemResult.self))
        case "complete": self = .complete(try value(Completion.self))
        default:
            throw DecodingError.dataCorruptedError(forKey: .t, in: container, debugDescription: "unknown message type \(type)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .offer(let offer):
            try container.encode("offer", forKey: .t)
            try container.encode(offer, forKey: .v)
        case .accepted(let acceptance):
            try container.encode("accepted", forKey: .t)
            try container.encode(acceptance, forKey: .v)
        case .declined(let reason):
            try container.encode("declined", forKey: .t)
            try container.encode(reason, forKey: .v)
        case .begin:
            try container.encode("begin", forKey: .t)
            try container.encode(true, forKey: .v)
        case .itemStart(let header):
            try container.encode("itemStart", forKey: .t)
            try container.encode(header, forKey: .v)
        case .itemEnd(let digest):
            try container.encode("itemEnd", forKey: .t)
            try container.encode(digest, forKey: .v)
        case .itemFailed(let failure):
            try container.encode("itemFailed", forKey: .t)
            try container.encode(failure, forKey: .v)
        case .finish:
            try container.encode("finish", forKey: .t)
            try container.encode(true, forKey: .v)
        case .cancel(let notice):
            try container.encode("cancel", forKey: .t)
            try container.encode(notice, forKey: .v)
        case .itemResult(let result):
            try container.encode("itemResult", forKey: .t)
            try container.encode(result, forKey: .v)
        case .complete(let completion):
            try container.encode("complete", forKey: .t)
            try container.encode(completion, forKey: .v)
        }
    }

    public func encoded() throws -> Data { try JSONEncoder().encode(self) }

    public static func decode(_ data: Data) throws -> Message { try JSONDecoder().decode(Message.self, from: data) }
}

extension ItemOutcome {
    private enum CodingKeys: String, CodingKey { case saved, failed }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let path = try container.decodeIfPresent([String].self, forKey: .saved) {
            self = .saved(path: path)
        } else {
            self = .failed(try container.decode(String.self, forKey: .failed))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .saved(let path): try container.encode(path, forKey: .saved)
        case .failed(let message): try container.encode(message, forKey: .failed)
        }
    }
}
