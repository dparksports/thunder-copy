import Darwin
import Foundation

/// What a file *is* on this Mac, beyond its bytes.
public struct FileMetadata: Hashable, Sendable {
    public var kind: ItemKind
    public var size: UInt64
    public var permissions: UInt16
    public var modifiedNs: Int64
    public var createdNs: Int64?
    public var symlinkTarget: String?
    public var xattrs: [XattrRecord]
}

/// Small POSIX wrappers. Everything here is best effort per attribute: a
/// permission, date or tag that can't be set never fails the whole file.
public enum FileIO {
    public static let partSuffix = ".thundercopy-part"

    // MARK: Reading

    public static func stat(_ path: String) throws -> Darwin.stat {
        var status = Darwin.stat()
        guard Darwin.lstat(path, &status) == 0 else {
            throw TransferError.unreadable((path as NSString).lastPathComponent)
        }
        return status
    }

    public static func kind(of status: Darwin.stat) -> ItemKind? {
        switch status.st_mode & mode_t(S_IFMT) {
        case mode_t(S_IFREG): return .file
        case mode_t(S_IFDIR): return .directory
        case mode_t(S_IFLNK): return .symbolicLink
        default: return nil
        }
    }

    public static func nanoseconds(_ time: timespec) -> Int64 {
        Int64(time.tv_sec) * 1_000_000_000 + Int64(time.tv_nsec)
    }

    /// nil for anything this app doesn't carry (sockets, devices, FIFOs) or that can't be read.
    public static func readMetadata(atPath path: String) -> FileMetadata? {
        guard let status = try? stat(path), let kind = kind(of: status) else { return nil }
        return FileMetadata(kind: kind,
                            size: kind == .file ? UInt64(max(0, status.st_size)) : 0,
                            permissions: UInt16(status.st_mode & 0o7777),
                            modifiedNs: nanoseconds(status.st_mtimespec),
                            createdNs: nanoseconds(status.st_birthtimespec),
                            symlinkTarget: kind == .symbolicLink ? readLink(atPath: path) : nil,
                            xattrs: kind == .symbolicLink ? [] : readXattrs(atPath: path))
    }

    public static func readLink(atPath path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let length = readlink(path, &buffer, buffer.count)
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    /// The names arrive as one NUL-separated list. Walking the bytes (rather than
    /// building one string, which stops at the first name) keeps every attribute.
    public static func readXattrs(atPath path: String) -> [XattrRecord] {
        let length = listxattr(path, nil, 0, XATTR_NOFOLLOW)
        guard length > 0 else { return [] }
        var names = [CChar](repeating: 0, count: length)
        guard listxattr(path, &names, names.count, XATTR_NOFOLLOW) == length else { return [] }

        var records: [XattrRecord] = []
        var start = 0
        for index in 0..<length where names[index] == 0 {
            if index > start, let name = String(bytes: names[start..<index].map(UInt8.init(bitPattern:)), encoding: .utf8),
               let value = readXattr(name: name, atPath: path) {
                records.append(XattrRecord(name: name, value: value))
            }
            start = index + 1
        }
        return records
    }

    /// nil when the attribute doesn't exist or can't be read. An empty value is a real value.
    private static func readXattr(name: String, atPath path: String) -> Data? {
        let size = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
        guard size >= 0, size <= 64 * 1024 * 1024 else { return nil }
        guard size > 0 else { return Data() }
        var value = Data(count: size)
        let read = value.withUnsafeMutableBytes { buffer in getxattr(path, name, buffer.baseAddress, size, 0, XATTR_NOFOLLOW) }
        guard read == size else { return nil }
        return value
    }

    // MARK: Writing

    /// Returns the names that couldn't be set.
    @discardableResult
    public static func writeXattrs(_ xattrs: [XattrRecord], toPath path: String) -> [String] {
        var failed: [String] = []
        for record in xattrs {
            let ok = record.value.withUnsafeBytes { buffer -> Bool in
                // An empty value is legal and must be stored as a zero-length attribute.
                setxattr(path, record.name, buffer.baseAddress, record.value.count, 0, XATTR_NOFOLLOW) == 0
            }
            if !ok { failed.append(record.name) }
        }
        return failed
    }

    public static func setPermissions(_ permissions: UInt16, atPath path: String) {
        chmod(path, mode_t(permissions) & 0o7777)
    }

    /// Sets the modification date without touching anything else.
    public static func setModifiedTime(_ ns: Int64, atPath path: String, followSymlinks: Bool = false) {
        guard ns >= 0 else { return }
        // -2 is UTIME_OMIT: leave the access time alone.
        var times = [timespec(tv_sec: -2, tv_nsec: -2),
                     timespec(tv_sec: Int(ns / 1_000_000_000), tv_nsec: Int(ns % 1_000_000_000))]
        _ = times.withUnsafeMutableBufferPointer { buffer in
            utimensat(AT_FDCWD, path, buffer.baseAddress, followSymlinks ? 0 : AT_SYMLINK_NOFOLLOW)
        }
    }

    private static let ATTR_CMN_CRTIME: UInt32 = 0x00000200

    public static func setCreatedTime(_ ns: Int64, atPath path: String) {
        guard ns >= 0 else { return }
        var attributes = attrlist(bitmapcount: 5, reserved: 0, commonattr: attrgroup_t(ATTR_CMN_CRTIME),
                                  volattr: 0, dirattr: 0, fileattr: 0, forkattr: 0)
        var time = timespec(tv_sec: Int(ns / 1_000_000_000), tv_nsec: Int(ns % 1_000_000_000))
        setattrlist(path, &attributes, &time, MemoryLayout<timespec>.stride, 0)
    }

    /// Applies everything except the modification date, which callers set last
    /// because the other steps can nudge it.
    public static func apply(_ metadata: FileMetadata, toPath path: String) {
        setPermissions(metadata.permissions, atPath: path)
        writeXattrs(metadata.xattrs, toPath: path)
        if let created = metadata.createdNs { setCreatedTime(created, atPath: path) }
        setModifiedTime(metadata.modifiedNs, atPath: path, followSymlinks: metadata.kind != .symbolicLink)
    }

    // MARK: Naming

    /// Finder's "Keep Both" style: "Report 2.pdf", "Photos 2". A leading dot
    /// is kept in front ("Notes 2.txt" for ".notes.txt" becomes ".notes 2.txt").
    public static func keepBothName(base: String, number: Int) -> String {
        let (stem, ext) = splitExtension(base)
        return "\(stem) \(number)\(ext)"
    }

    private static func splitExtension(_ name: String) -> (String, String) {
        // ".bashrc" has no extension; "archive.tar.gz" splits at the last dot.
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex, name.index(after: dot) != name.endIndex else {
            return (name, "")
        }
        return (String(name[..<dot]), String(name[dot...]))
    }

    /// The path itself, or "name 2", "name 3"... until nothing occupies it.
    /// `taken` is consulted for each candidate so callers can see files, folders and in-progress parts alike.
    public static func availableName(in directory: URL, name: String, isTaken: (String) -> Bool) -> [String] {
        var candidate = name
        var number = 1
        while isTaken(candidate) {
            number += 1
            candidate = keepBothName(base: name, number: number)
        }
        return [candidate]
    }

    /// Rejects anything but plain path components: no separators, no "." or "..".
    public static func isSafeComponent(_ component: String) -> Bool {
        !component.isEmpty && component != "." && component != ".."
            && !component.contains("/") && !component.contains("\0") && component != String(repeating: ".", count: component.count)
    }

    /// True when the error means "no space left on this volume".
    public static func isDiskFull(_ error: Error) -> Bool {
        (error as NSError).code == Int(ENOSPC)
    }

    public static func errnoMessage() -> String { String(cString: strerror(errno)) }
}
