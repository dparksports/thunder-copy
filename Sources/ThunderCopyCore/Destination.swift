import Darwin
import Foundation

/// Why a folder can't take an incoming transfer.
public enum DestinationProblem: Hashable, Sendable {
    case notAFolder
    case notWritable
    case notEnoughSpace(shortBy: UInt64)
}

/// Whether a folder can receive `requiredBytes`, checked before anyone is asked to accept.
public struct DestinationStatus: Hashable, Sendable {
    public let url: URL
    public let volumeName: String
    /// nil when the system wouldn't say.
    public let freeBytes: UInt64?
    public let problem: DestinationProblem?

    public var isReady: Bool { problem == nil }

    /// A sentence for the request sheet; nil when everything is fine.
    public var message: String? {
        switch problem {
        case .notAFolder: return "A file already has this folder's name."
        case .notWritable: return "ThunderCopy can't save files to this folder. Choose another one."
        case .notEnoughSpace(let shortBy):
            return "Not enough free space on “\(volumeName)”. \(Format.bytes(shortBy)) more is needed."
        case nil: return nil
        }
    }
}

public enum DestinationCheck {
    /// Creates the folder when it doesn't exist yet, then tries to write to it for real:
    /// permission bits alone don't reveal that macOS is protecting Downloads or the Desktop.
    public static func evaluate(_ url: URL, requiredBytes: UInt64 = 0) -> DestinationStatus {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        if !fm.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            try? fm.createDirectory(at: url, withIntermediateDirectories: true)
            isDirectory = ObjCBool(true)
        }
        // Read after creating, so a folder that didn't exist yet still knows its volume.
        let volumeName = (try? url.resourceValues(forKeys: [.volumeLocalizedNameKey]))?.volumeLocalizedName ?? "this Mac"
        guard isDirectory.boolValue else {
            return DestinationStatus(url: url, volumeName: volumeName, freeBytes: nil, problem: .notAFolder)
        }

        let free = freeBytes(of: url)
        if let free, requiredBytes > free {
            return DestinationStatus(url: url, volumeName: volumeName, freeBytes: free,
                                     problem: .notEnoughSpace(shortBy: requiredBytes - free))
        }
        if !isWritable(url) {
            return DestinationStatus(url: url, volumeName: volumeName, freeBytes: free, problem: .notWritable)
        }
        return DestinationStatus(url: url, volumeName: volumeName, freeBytes: free, problem: nil)
    }

    /// Space the system expects to be able to give us, which counts purgeable files.
    public static func freeBytes(of url: URL) -> UInt64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage.flatMap { $0 > 0 ? UInt64($0) : 0 }
    }

    static func isWritable(_ url: URL) -> Bool {
        let probe = url.appendingPathComponent(".thundercopy-write-test-\(getpid())-\(randomBytes(4).map { String(format: "%02x", $0) }.joined())")
        let fd = open(probe.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { return false }
        close(fd)
        unlink(probe.path)
        return true
    }
}
