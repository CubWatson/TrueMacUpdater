import Foundation

/// One entry of the Homebrew cask catalog, reduced to what TrueMacUpdater needs.
public struct CaskInfo: Hashable, Sendable {
    public var token: String
    public var displayName: String
    /// Full Homebrew version, e.g. `5.4.0,30093`.
    public var version: String
    public var homepage: URL?
    /// File names of the `.app` bundles this cask installs.
    public var appNames: [String]
    /// The app updates itself, so Homebrew's own record of its version goes stale.
    public var autoUpdates: Bool
    public var disabled: Bool
    /// Lower-cased text of the cask's uninstall/zap rules, which is where bundle identifiers appear.
    var evidence: String
    var hosts: [String]

    /// The part of the version that corresponds to the app's visible version (`5.4.0` of `5.4.0,30093`).
    public var comparableVersion: String {
        String(version.split(separator: ",", maxSplits: 1).first ?? Substring(version))
    }

    /// Every component of the version, for matching against a build number.
    var versionComponents: [String] {
        version.split(separator: ",").map(String.init)
    }
}

/// The public catalog of every Homebrew cask, used to find updates for apps that were installed by hand.
///
/// This is what lets TrueMacUpdater handle an app it has never seen before: if Homebrew knows the app, TrueMacUpdater
/// knows its latest version and how to install it.
public struct CaskCatalog: Sendable {
    public private(set) var casks: [String: CaskInfo] = [:]
    private var byAppName: [String: [String]] = [:]

    public static let endpoint = URL(string: "https://formulae.brew.sh/api/cask.json")!

    public var count: Int { casks.count }

    public init(casks: [CaskInfo]) {
        for cask in casks {
            self.casks[cask.token] = cask
            for app in cask.appNames {
                byAppName[app.lowercased(), default: []].append(cask.token)
            }
        }
    }

    public func cask(_ token: String) -> CaskInfo? { casks[token] }

    // MARK: - Loading

    public enum LoadError: LocalizedError {
        case unavailable(String)
        public var errorDescription: String? {
            switch self {
            case .unavailable(let why): return "The Homebrew app catalog could not be loaded (\(why))."
            }
        }
    }

    static var cacheURL: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("TrueMacUpdater/cask-catalog.json")
    }

    /// Loads the catalog, downloading it if the cached copy is older than `maxAge`.
    /// Falls back to a stale cached copy when the network is unavailable.
    public static func load(maxAge: TimeInterval = 30 * 60) async throws -> CaskCatalog {
        let cache = cacheURL
        let fm = FileManager.default
        let modified = (try? fm.attributesOfItem(atPath: cache.path))?[.modificationDate] as? Date

        if let modified, Date().timeIntervalSince(modified) < maxAge,
           let data = try? Data(contentsOf: cache), let catalog = try? parse(data) {
            return catalog
        }

        do {
            var request = URLRequest(url: endpoint, timeoutInterval: 60)
            request.setValue("TrueMacUpdater", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw LoadError.unavailable("server returned an error")
            }
            let catalog = try parse(data)
            try? fm.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: cache, options: .atomic)
            return catalog
        } catch {
            if let data = try? Data(contentsOf: cache), let catalog = try? parse(data) {
                return catalog
            }
            throw LoadError.unavailable(error.localizedDescription)
        }
    }

    /// Parses the JSON served at `endpoint`.
    public static func parse(_ data: Data) throws -> CaskCatalog {
        guard let entries = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw LoadError.unavailable("unexpected format")
        }
        let platform = platformKey()
        return CaskCatalog(casks: entries.compactMap { parse(entry: $0, platform: platform) })
    }

    private static func parse(entry original: [String: Any], platform: String?) -> CaskInfo? {
        var entry = original
        // Some casks ship different versions per OS/architecture; apply the one for this Mac.
        if let platform,
           let variations = entry["variations"] as? [String: Any],
           let override = variations[platform] as? [String: Any] {
            entry.merge(override) { _, new in new }
        }

        guard let token = entry["token"] as? String, let version = entry["version"] as? String else {
            return nil
        }
        let artifacts = entry["artifacts"] as? [[String: Any]] ?? []

        var appNames: [String] = []
        var evidence: [String] = []
        for artifact in artifacts {
            if let apps = artifact["app"] as? [Any] {
                appNames.append(contentsOf: installedAppNames(apps, outerTarget: artifact["target"] as? String))
            }
            for key in ["uninstall", "zap"] {
                if let rules = artifact[key] { collectStrings(rules, into: &evidence) }
            }
        }

        let homepage = (entry["homepage"] as? String).flatMap(URL.init(string:))
        let download = (entry["url"] as? String).flatMap(URL.init(string:))
        let names = entry["name"] as? [String] ?? []

        return CaskInfo(
            token: token,
            displayName: names.first ?? token,
            version: version,
            homepage: homepage,
            appNames: appNames,
            autoUpdates: entry["auto_updates"] as? Bool ?? false,
            disabled: entry["disabled"] as? Bool ?? false,
            evidence: evidence.joined(separator: "\n").lowercased(),
            hosts: [homepage?.host, download?.host].compactMap { $0?.lowercased() }
        )
    }

    /// The name an `app` artifact ends up with in /Applications. A cask can rename the bundle with
    /// `target:`, either inside the list or (in newer API output) next to it.
    private static func installedAppNames(_ list: [Any], outerTarget: String?) -> [String] {
        if let outerTarget, outerTarget.hasSuffix(".app") {
            return [(outerTarget as NSString).lastPathComponent]
        }
        for element in list {
            if let options = element as? [String: Any], let target = options["target"] as? String,
               target.hasSuffix(".app") {
                return [(target as NSString).lastPathComponent]
            }
        }
        return list.compactMap { ($0 as? String).map { ($0 as NSString).lastPathComponent } }
            .filter { $0.hasSuffix(".app") }
    }

    private static func collectStrings(_ value: Any, into strings: inout [String]) {
        switch value {
        case let string as String: strings.append(string)
        case let array as [Any]: array.forEach { collectStrings($0, into: &strings) }
        case let dictionary as [String: Any]: dictionary.values.forEach { collectStrings($0, into: &strings) }
        default: break
        }
    }

    /// Homebrew's name for this Mac's OS and architecture, e.g. `arm64_sequoia`.
    static func platformKey(
        major: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
    ) -> String? {
        let names = [11: "big_sur", 12: "monterey", 13: "ventura", 14: "sonoma",
                     15: "sequoia", 26: "tahoe", 27: "golden_gate"]
        guard let name = names[major] else { return nil }
        #if arch(arm64)
        return "arm64_" + name
        #else
        return name
        #endif
    }

    // MARK: - Matching

    public struct Match: Hashable, Sendable {
        public var cask: CaskInfo
        public var confidence: MatchConfidence
    }

    /// Finds the cask that installs `app`, if exactly one plausible candidate exists.
    ///
    /// A match starts from the bundle's file name. It is `verified` when the cask also mentions the
    /// app's bundle identifier or lives on the vendor's domain; otherwise it is `nameOnly`.
    /// Ambiguous name-only matches return nil rather than guess.
    public func match(_ app: InstalledApp) -> Match? {
        let candidates = (byAppName[app.fileName.lowercased()] ?? [])
            .compactMap { casks[$0] }
            .filter { !$0.disabled }
        guard !candidates.isEmpty else { return nil }

        let verified = candidates.filter { Self.hasEvidence(for: app, in: $0) }
        if let pick = Self.preferStable(verified) {
            return Match(cask: pick, confidence: .verified)
        }
        if verified.isEmpty, candidates.count == 1 {
            return Match(cask: candidates[0], confidence: .nameOnly)
        }
        if verified.isEmpty, let stable = Self.onlyStable(candidates) {
            return Match(cask: stable, confidence: .nameOnly)
        }
        return nil
    }

    /// Among several casks for the same app (`firefox`, `firefox@beta`), the plain release channel.
    private static func preferStable(_ casks: [CaskInfo]) -> CaskInfo? {
        if casks.count <= 1 { return casks.first }
        return onlyStable(casks)
    }

    private static func onlyStable(_ casks: [CaskInfo]) -> CaskInfo? {
        let stable = casks.filter { !$0.token.contains("@") }
        return stable.count == 1 ? stable[0] : nil
    }

    static func hasEvidence(for app: InstalledApp, in cask: CaskInfo) -> Bool {
        guard let bundleID = app.bundleID?.lowercased(), !bundleID.isEmpty else { return false }
        if containsIdentifier(bundleID, in: cask.evidence) { return true }

        // "dev.zed.Zed" -> "zed.dev": the vendor's domain, which the cask's homepage or download uses.
        let labels = bundleID.split(separator: ".")
        guard labels.count >= 2, !["com.apple", "com.github", "io.github"].contains(labels.prefix(2).joined(separator: ".")) else {
            return false
        }
        let domain = "\(labels[1]).\(labels[0])"
        return cask.hosts.contains { $0 == domain || $0.hasSuffix("." + domain) }
    }

    /// True when `identifier` appears in `text` as a whole identifier, not as the start of a longer one
    /// (`dev.zed.zed` must not match `dev.zed.zed-preview`).
    static func containsIdentifier(_ identifier: String, in text: String) -> Bool {
        var searchRange = text.startIndex..<text.endIndex
        while let range = text.range(of: identifier, range: searchRange) {
            let before = range.lowerBound == text.startIndex ? nil : text[text.index(before: range.lowerBound)]
            let after = range.upperBound == text.endIndex ? nil : text[range.upperBound]
            let cleanStart = before.map { !($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") } ?? true
            let cleanEnd = after.map { !($0.isLetter || $0.isNumber || $0 == "-") } ?? true
            if cleanStart, cleanEnd { return true }
            searchRange = range.upperBound..<text.endIndex
        }
        return false
    }

    // MARK: - Version comparison

    /// Compares an app on disk with a cask. Returns nil when the two can't be meaningfully compared
    /// (the cask is unversioned, or the app reports no version).
    public static func isOutdated(app: InstalledApp, cask: CaskInfo) -> Bool? {
        guard cask.version != "latest", let installedString = app.version else { return nil }
        let available = Version(cask.comparableVersion)
        let installed = Version(installedString)
        guard available.isComparable, installed.isComparable else { return nil }
        if installed >= available { return false }

        // Some casks are versioned by build number rather than the visible version.
        if let build = app.build, cask.versionComponents.contains(build) { return false }
        return true
    }
}
