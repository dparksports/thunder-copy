import Foundation

/// What the person using this Mac chose, kept in UserDefaults.
public final class SettingsStore: @unchecked Sendable {
    public static let changed = Notification.Name("ThunderCopySettingsChanged")

    private let defaults: UserDefaults
    private enum Key {
        static let deviceName = "deviceName"
        static let destinationPath = "destinationPath"
        static let autoAcceptTrusted = "autoAcceptTrusted"
        static let playsSounds = "playsSounds"
        static let unencryptedOnWired = "unencryptedOnWired"
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// ~/Downloads/ThunderCopy, where received files go unless the person picks another folder.
    /// The command-line tool is called that too, and someone who extracted it into Downloads
    /// has a file sitting where this folder belongs; then received files go next to it.
    public static func preferredDefault(in downloads: URL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]) -> URL {
        let folder = downloads.appendingPathComponent("ThunderCopy", isDirectory: true)
        var isDirectory: ObjCBool = false
        let taken = FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory)
        return taken && !isDirectory.boolValue
            ? downloads.appendingPathComponent("ThunderCopy Received", isDirectory: true)
            : folder
    }

    public static func computerName() -> String {
        Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    }

    public var hasCustomDeviceName: Bool {
        !(defaults.string(forKey: Key.deviceName) ?? "").isEmpty
    }

    /// The name other Macs see: this Mac's name, unless the person renamed it.
    public var deviceName: String {
        get {
            let stored = defaults.string(forKey: Key.deviceName)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return stored.isEmpty ? Self.computerName() : stored
        }
        set {
            defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Key.deviceName)
            notify()
        }
    }

    public var destination: URL {
        get {
            if let stored = defaults.string(forKey: Key.destinationPath), !stored.isEmpty {
                return URL(fileURLWithPath: stored, isDirectory: true)
            }
            return Self.preferredDefault()
        }
        set {
            defaults.set(newValue.path, forKey: Key.destinationPath)
            notify()
        }
    }

    /// Whether the chosen folder is on disk right now (it may be on an unplugged drive).
    public var destinationIsAvailable: Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// Skip the question for Macs this one has already paired with.
    public var acceptsFromTrustedAutomatically: Bool {
        get { defaults.bool(forKey: Key.autoAcceptTrusted) }
        set {
            defaults.set(newValue, forKey: Key.autoAcceptTrusted)
            notify()
        }
    }

    /// Play subtle system cues when requests arrive or transfers finish.
    public var playsSounds: Bool {
        get { defaults.object(forKey: Key.playsSounds) as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: Key.playsSounds)
            notify()
        }
    }

    /// Skip AES-GCM encryption on Thunderbolt and wired Ethernet links for maximum throughput.
    /// Pairing and per-file SHA-256 verification remain active.
    public var unencryptedOnWired: Bool {
        get { defaults.bool(forKey: Key.unencryptedOnWired) }
        set {
            defaults.set(newValue, forKey: Key.unencryptedOnWired)
            notify()
        }
    }

    private func notify() {
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }
}
