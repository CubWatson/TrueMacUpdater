import Foundation

/// An application bundle found on disk, before TrueMacUpdater has worked out how it updates.
public struct InstalledApp: Hashable, Sendable {
    public var path: String
    /// File name without `.app`, e.g. "Zed".
    public var name: String
    public var bundleID: String?
    /// `CFBundleShortVersionString`, the version people see.
    public var version: String?
    /// `CFBundleVersion`, the build number Sparkle compares.
    public var build: String?
    public var hasAppStoreReceipt: Bool
    public var sparkleFeed: URL?
    public var sparklePublicKey: String?
    /// Ships the Sparkle or Squirrel framework, i.e. it has its own updater even if TrueMacUpdater can't drive it.
    public var hasBuiltInUpdater: Bool

    public var fileName: String { (path as NSString).lastPathComponent }

    /// Apps that ship with macOS and are updated by Software Update, not individually.
    public var isSystemApp: Bool {
        guard !hasAppStoreReceipt else { return false }
        if path.hasPrefix("/System/") { return true }
        return bundleID?.hasPrefix("com.apple.") == true
    }

    /// Reads one bundle. Returns nil if `path` is not a readable application bundle.
    public static func read(at path: String) -> InstalledApp? {
        let contents = (path as NSString).appendingPathComponent("Contents")
        let plistURL = URL(fileURLWithPath: contents).appendingPathComponent("Info.plist")
        guard let info = NSDictionary(contentsOf: plistURL) as? [String: Any] else { return nil }

        let fm = FileManager.default
        func exists(_ relative: String) -> Bool {
            fm.fileExists(atPath: (contents as NSString).appendingPathComponent(relative))
        }
        func string(_ key: String) -> String? {
            guard let value = info[key] as? String else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        let fileName = (path as NSString).lastPathComponent
        return InstalledApp(
            path: path,
            name: (fileName as NSString).deletingPathExtension,
            bundleID: string("CFBundleIdentifier"),
            version: string("CFBundleShortVersionString") ?? string("CFBundleVersion"),
            build: string("CFBundleVersion"),
            hasAppStoreReceipt: exists("_MASReceipt/receipt"),
            sparkleFeed: string("SUFeedURL").flatMap(URL.init(string:)),
            sparklePublicKey: string("SUPublicEDKey"),
            hasBuiltInUpdater: exists("Frameworks/Sparkle.framework")
                || exists("Frameworks/Squirrel.framework")
                || exists("Frameworks/ShipIt")
        )
    }
}

public enum AppScanner {
    /// The folders macOS treats as application folders.
    public static var defaultRoots: [String] {
        ["/Applications", NSHomeDirectory() + "/Applications"]
    }

    /// Finds every `.app` in `roots`, looking inside ordinary subfolders (such as `/Applications/Utilities`)
    /// but never inside another app bundle.
    public static func scan(roots: [String] = defaultRoots, maxDepth: Int = 2) -> [InstalledApp] {
        var found: [String: InstalledApp] = [:]
        for root in roots {
            collect(directory: root, depth: 0, maxDepth: maxDepth, into: &found)
        }
        return found.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    private static func collect(
        directory: String, depth: Int, maxDepth: Int, into found: inout [String: InstalledApp]
    ) {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return }
        for entry in entries where !entry.hasPrefix(".") {
            let path = (directory as NSString).appendingPathComponent(entry)
            if entry.hasSuffix(".app") {
                // Two paths can lead to one bundle (symlinks); keep the first.
                let resolved = (path as NSString).resolvingSymlinksInPath
                if found[resolved] == nil, let app = InstalledApp.read(at: path) {
                    found[resolved] = app
                }
            } else if depth + 1 < maxDepth {
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
                    collect(directory: path, depth: depth + 1, maxDepth: maxDepth, into: &found)
                }
            }
        }
    }
}
