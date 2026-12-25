import Foundation

/// The updater an app carries inside itself, as far as its bundle shows.
public enum BuiltInUpdater: String, Codable, Hashable, Sendable {
    case sparkle
    /// Squirrel.Mac, the updater most Electron apps use.
    case squirrel
    /// electron-updater: the app ships an `app-update.yml` naming its update feed.
    case electronBuilder
    /// Mozilla's updater (Firefox and its relatives).
    case mozilla
    /// Google's updater (Keystone).
    case google

    /// The name to use in a sentence, e.g. "Updates itself (Squirrel)".
    public var displayName: String {
        switch self {
        case .sparkle: return "Sparkle"
        case .squirrel: return "Squirrel"
        case .electronBuilder: return "electron-updater"
        case .mozilla: return "Mozilla updater"
        case .google: return "Google updater"
        }
    }
}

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
    /// `SUFeedURL` from Info.plist.
    public var sparkleFeed: URL?
    public var sparklePublicKey: String?
    /// The updater the app carries, even when TrueMacUpdater can't drive it.
    public var updater: BuiltInUpdater?
    /// The Apple Developer team that signed the bundle. Nil for unsigned or ad-hoc signed apps.
    public var teamID: String?
    /// `path` with symbolic links resolved. `/Applications/Safari.app` resolves into `/System/`.
    public var resolvedPath: String
    /// Set when the bundle's main executable is a symbolic link to a file outside the bundle:
    /// the bundle is only a launcher for that file, not a product of its own.
    public var externalExecutable: String?
    /// `Contents/Resources/app-update.yml`, written by electron-builder, when present.
    public var electronUpdateFile: String?
    /// The preferences domain Sparkle saves its settings in (`SUDefaultsDomain`, else the bundle id).
    public var sparkleDefaultsDomain: String?
    /// The main executable, `Contents/MacOS/<CFBundleExecutable>`.
    public var executablePath: String?
    /// `LSMinimumSystemVersion`: the oldest macOS the app runs on.
    public var minimumSystem: String?
    /// For a web app made by a browser ("Install this page as an app"): the browser it opens in.
    public var webAppBrowser: String?
    /// An iPhone or iPad app running on this Mac.
    public var isMobileApp = false
    /// The names the app gives itself, for recognising an announcement of a new version.
    public var productNames: [String] = []
    /// False when the bundle names no icon, so macOS shows a blank one.
    public var hasIcon = true

    public init(
        path: String, name: String, bundleID: String?, version: String?, build: String? = nil,
        hasAppStoreReceipt: Bool = false, sparkleFeed: URL? = nil, sparklePublicKey: String? = nil,
        updater: BuiltInUpdater? = nil, teamID: String? = nil, resolvedPath: String? = nil,
        externalExecutable: String? = nil, electronUpdateFile: String? = nil,
        sparkleDefaultsDomain: String? = nil, executablePath: String? = nil, minimumSystem: String? = nil
    ) {
        self.path = path
        self.name = name
        self.bundleID = bundleID
        self.version = version
        self.build = build
        self.hasAppStoreReceipt = hasAppStoreReceipt
        self.sparkleFeed = sparkleFeed
        self.sparklePublicKey = sparklePublicKey
        self.updater = updater
        self.teamID = teamID
        self.resolvedPath = resolvedPath ?? path
        self.externalExecutable = externalExecutable
        self.electronUpdateFile = electronUpdateFile
        self.sparkleDefaultsDomain = sparkleDefaultsDomain ?? bundleID
        self.executablePath = executablePath
        self.minimumSystem = minimumSystem
    }

    public var fileName: String { (path as NSString).lastPathComponent }

    /// Ships an updater of its own, i.e. it keeps itself current even if TrueMacUpdater can't see how.
    public var hasBuiltInUpdater: Bool { updater != nil }

    /// Apps that ship with macOS and are updated by Software Update, not individually.
    ///
    /// Decided by where the bundle really lives: built-in apps sit on the sealed system volume
    /// (`/Applications/Safari.app` is a link into it). An Apple app the owner downloaded, such as a
    /// developer tool, lives in `/Applications` like any other app and is not part of macOS.
    public var isSystemApp: Bool {
        guard !hasAppStoreReceipt else { return false }
        return resolvedPath.hasPrefix("/System/")
    }

    /// Another updater that installed this app and keeps it current, if there is one.
    public var managedBy: String? {
        let fromSetapp = path.contains("/Setapp/") || bundleID?.lowercased().hasSuffix("-setapp") == true
        return fromSetapp ? "Setapp" : nil
    }

    /// Made by Apple (but see `isSystemApp` for whether it is part of macOS).
    public var isAppleApp: Bool { bundleID?.lowercased().hasPrefix("com.apple.") == true }

    /// Reads one bundle. Returns nil if `path` is not a readable application bundle.
    public static func read(at path: String) -> InstalledApp? {
        let contents = (path as NSString).appendingPathComponent("Contents")
        let plistURL = URL(fileURLWithPath: contents).appendingPathComponent("Info.plist")
        guard let info = NSDictionary(contentsOf: plistURL) as? [String: Any] else { return readMobile(at: path) }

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
        let bundleID = string("CFBundleIdentifier")
        let resolved = (path as NSString).resolvingSymlinksInPath

        let executable = string("CFBundleExecutable").map {
            (contents as NSString).appendingPathComponent("MacOS/\($0)")
        }
        var external: String?
        if let executable, let target = try? fm.destinationOfSymbolicLink(atPath: executable) {
            // A relative link is relative to the folder the link is in.
            let absolute = target.hasPrefix("/")
                ? target
                : ((executable as NSString).deletingLastPathComponent as NSString).appendingPathComponent(target)
            // Judge by where the link finally leads, but keep the name it was given: a link to
            // `~/.local/bin/claude` is "claude" even if that is itself a link to a versioned file.
            let final = (absolute as NSString).resolvingSymlinksInPath
            if !final.hasPrefix(resolved + "/") { external = (absolute as NSString).standardizingPath }
        }

        let updateFile = (contents as NSString).appendingPathComponent("Resources/app-update.yml")
        let hasUpdateFile = fm.fileExists(atPath: updateFile)

        // Sparkle can be linked into the executable, leaving no framework folder, so its
        // Info.plist keys count as evidence too.
        let sparkleKeys = ["SUFeedURL", "SUPublicEDKey", "SUPublicDSAKeyFile", "SUEnableAutomaticChecks",
                           "SUScheduledCheckInterval", "SUEnableInstallerLauncherService"]
        let hasSparkleKeys = sparkleKeys.contains { info[$0] != nil }
        let updater: BuiltInUpdater?
        if exists("Frameworks/Sparkle.framework") || hasSparkleKeys {
            updater = .sparkle
        } else if hasUpdateFile {
            updater = .electronBuilder
        } else if exists("Frameworks/Squirrel.framework") || exists("Frameworks/ShipIt") {
            updater = .squirrel
        } else if exists("MacOS/updater.app") {
            updater = .mozilla
        } else if info["KSProductID"] != nil || info["KSUpdateURL"] != nil {
            updater = .google
        } else {
            updater = nil
        }

        var app = InstalledApp(
            path: path,
            name: (fileName as NSString).deletingPathExtension,
            bundleID: bundleID,
            version: string("CFBundleShortVersionString") ?? string("CFBundleVersion"),
            build: string("CFBundleVersion"),
            hasAppStoreReceipt: exists("_MASReceipt/receipt"),
            sparkleFeed: string("SUFeedURL").flatMap(URL.init(string:)),
            sparklePublicKey: string("SUPublicEDKey"),
            updater: updater,
            teamID: CodeSignature.read(at: path)?.teamID,
            resolvedPath: resolved,
            externalExecutable: external,
            electronUpdateFile: hasUpdateFile ? updateFile : nil,
            sparkleDefaultsDomain: string("SUDefaultsDomain") ?? bundleID,
            executablePath: executable,
            minimumSystem: string("LSMinimumSystemVersion")
        )
        app.webAppBrowser = browser(forWebApp: info, bundleID: bundleID)
        app.productNames = productNames(info, fileName: app.name, version: app.version)
        app.hasIcon = ["CFBundleIconFile", "CFBundleIconName", "CFBundleIconFiles", "CFBundleIcons"].contains { info[$0] != nil }
            || exists("../Icon\r")
        return app
    }

    /// The file name, the bundle's names, and what precedes the version in the two keys that
    /// spell out both ("FileZilla Client 3.72.1, Copyright …"), when that includes the app's name.
    static func productNames(_ info: [String: Any], fileName: String, version: String?) -> [String] {
        var names = [fileName]
        for key in ["CFBundleDisplayName", "CFBundleName"] {
            if let name = info[key] as? String { names.append(name) }
        }
        if let version, !version.isEmpty {
            for key in ["CFBundleLongVersionString", "CFBundleGetInfoString"] {
                guard let text = info[key] as? String, let hit = text.range(of: " " + version) else { continue }
                // "1.2" must not be read out of "1.25".
                if let next = text[hit.upperBound...].first, next.isNumber || next == "." { continue }
                let name = String(text[..<hit.lowerBound])
                if name.count <= 60, name.lowercased().contains(fileName.lowercased()) { names.append(name) }
            }
        }
        var seen = Set<String>()
        return names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    /// An iPhone or iPad app has no `Contents` folder. macOS wraps it: `Foo.app/Wrapper/Foo.app`
    /// is the app itself, with its Info.plist at the top, and the App Store's receipt for it is
    /// `Wrapper/iTunesMetadata.plist`.
    private static func readMobile(at path: String) -> InstalledApp? {
        let wrapper = (path as NSString).appendingPathComponent("Wrapper")
        let fm = FileManager.default
        guard let inner = (try? fm.contentsOfDirectory(atPath: wrapper))?.first(where: { $0.hasSuffix(".app") }),
              let info = NSDictionary(contentsOfFile: "\(wrapper)/\(inner)/Info.plist") as? [String: Any] else { return nil }
        let build = info["CFBundleVersion"] as? String
        var app = InstalledApp(
            path: path,
            name: ((path as NSString).lastPathComponent as NSString).deletingPathExtension,
            bundleID: info["CFBundleIdentifier"] as? String,
            version: info["CFBundleShortVersionString"] as? String ?? build,
            build: build,
            hasAppStoreReceipt: fm.fileExists(atPath: wrapper + "/iTunesMetadata.plist"),
            resolvedPath: (path as NSString).resolvingSymlinksInPath)
        app.isMobileApp = true
        return app
    }

    /// The browser behind a web app. Chrome and its relatives name themselves in the web app's
    /// Info.plist; Safari's web apps are recognised by their bundle identifier.
    static func browser(forWebApp info: [String: Any], bundleID: String?) -> String? {
        if bundleID?.hasPrefix("com.apple.Safari.WebApp.") == true { return "Safari" }
        guard info["CrAppModeShortcutID"] != nil else { return nil }
        let known = ["com.google.chrome": "Google Chrome", "com.microsoft.edgemac": "Microsoft Edge",
                     "com.brave.browser": "Brave Browser", "com.vivaldi.vivaldi": "Vivaldi", "org.chromium.chromium": "Chromium"]
        let browser = info["CrBundleIdentifier"] as? String
        return browser.flatMap { known[$0.lowercased()] } ?? "the browser that made it"
    }
}

public enum AppScanner {
    /// The folders macOS treats as application folders.
    ///
    /// For testing, `TMU_SCAN_ROOTS` (folders separated by `:`) replaces them, so the app window
    /// can be looked at with a scratch folder of apps in place of the real ones.
    public static var defaultRoots: [String] {
        if let override = ProcessInfo.processInfo.environment["TMU_SCAN_ROOTS"], !override.isEmpty {
            return override.split(separator: ":").map(String.init)
        }
        return ["/Applications", NSHomeDirectory() + "/Applications"]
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
