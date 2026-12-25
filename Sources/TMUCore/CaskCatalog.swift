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
    /// The file Homebrew would download for this Mac.
    public var url: URL?
    /// Hex SHA-256 of that file. Nil when the cask publishes none (`sha256 :no_check`).
    public var sha256: String?
    /// The cask is nothing more than one `.app` inside a plain archive, so TrueMacUpdater can
    /// install it itself. False for installer packages, casks with install scripts, casks that
    /// need other casks, and downloads that need special request headers.
    public var isSingleApp: Bool
    /// This Mac's macOS version and processor meet what the cask asks for.
    public var supportsThisMac: Bool

    public init(
        token: String, displayName: String, version: String, homepage: URL? = nil,
        appNames: [String] = [], autoUpdates: Bool = false, disabled: Bool = false,
        evidence: String = "", hosts: [String] = [], url: URL? = nil, sha256: String? = nil,
        isSingleApp: Bool = false, supportsThisMac: Bool = true
    ) {
        self.token = token
        self.displayName = displayName
        self.version = version
        self.homepage = homepage
        self.appNames = appNames
        self.autoUpdates = autoUpdates
        self.disabled = disabled
        self.evidence = evidence
        self.hosts = hosts
        self.url = url
        self.sha256 = sha256
        self.isSingleApp = isSingleApp
        self.supportsThisMac = supportsThisMac
    }

    /// The download TrueMacUpdater can install itself, or nil when this cask needs Homebrew.
    public var directDownload: Download? {
        guard isSingleApp, supportsThisMac, !disabled, version != "latest",
              let url, url.scheme?.lowercased() == "https" else { return nil }
        return Download(url: url, version: comparableVersion, sha256: sha256, origin: .cask(token: token))
    }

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
    /// When this copy was last known to be current, if it could not be refreshed just now.
    public private(set) var staleSince: Date?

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
            // The catalog is 20 MB. Naming the copy already here lets the server answer "still
            // the same" instead of sending it all again. That answer must reach this code, so
            // the system's own cache stays out of it.
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let tagFile = cache.appendingPathExtension("etag")
            let kept = modified == nil ? nil : (try? Data(contentsOf: cache)).flatMap { try? parse($0) }
            if kept != nil, let tag = try? String(contentsOf: tagFile, encoding: .utf8) {
                request.setValue(tag, forHTTPHeaderField: "If-None-Match")
            }
            let (data, response) = try await URLSession.shared.data(for: request)
            let http = response as? HTTPURLResponse
            if http?.statusCode == 304, let kept {
                try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: cache.path)
                return kept
            }
            guard let http, http.statusCode == 200 else {
                throw LoadError.unavailable("server returned an error")
            }
            let catalog = try parse(data)
            try? fm.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
            // The tag goes first and comes back last: a tag must never describe another file.
            try? fm.removeItem(at: tagFile)
            if (try? data.write(to: cache, options: .atomic)) != nil, let tag = http.value(forHTTPHeaderField: "ETag") {
                try? tag.write(to: tagFile, atomically: true, encoding: .utf8)
            }
            return catalog
        } catch {
            if let data = try? Data(contentsOf: cache), var catalog = try? parse(data) {
                catalog.staleSince = modified ?? .distantPast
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
        var appArtifacts = 0
        var needsHomebrew = false
        for artifact in artifacts {
            if let apps = artifact["app"] as? [Any] {
                appArtifacts += 1
                appNames.append(contentsOf: installedAppNames(apps, outerTarget: artifact["target"] as? String))
            }
            for key in ["uninstall", "zap"] {
                if let rules = artifact[key] { collectStrings(rules, into: &evidence) }
            }
            // Anything that runs an installer or a script, or places files besides the app.
            if !Set(artifact.keys).isDisjoint(with: installerArtifacts) { needsHomebrew = true }
        }

        let dependsOn = entry["depends_on"] as? [String: Any] ?? [:]
        if dependsOn["cask"] != nil || dependsOn["formula"] != nil { needsHomebrew = true }
        if let specs = entry["url_specs"] as? [String: Any], !specs.isEmpty { needsHomebrew = true }
        if !(entry["container"] is NSNull), entry["container"] != nil { needsHomebrew = true }
        // A cask with per-language downloads lists only its default language here; Homebrew
        // picks the right one, and installing the default over a localized app would be wrong.
        if let languages = entry["languages"] as? [Any], !languages.isEmpty { needsHomebrew = true }
        let checksum = (entry["sha256"] as? String).flatMap { $0.count == 64 ? $0.lowercased() : nil }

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
            hosts: [homepage?.host, download?.host].compactMap { $0?.lowercased() },
            url: download,
            sha256: checksum,
            isSingleApp: !needsHomebrew && appArtifacts == 1 && appNames.count == 1,
            supportsThisMac: meetsRequirements(dependsOn)
        )
    }

    /// Cask artifacts that mean "this is more than dragging one app into Applications".
    private static let installerArtifacts: Set<String> = [
        "pkg", "installer", "suite", "artifact", "preflight_steps", "postflight_steps",
        "uninstall_preflight_steps", "uninstall_postflight_steps",
    ]

    /// Evaluates a cask's `depends_on` for this Mac: the macOS version and the processor type.
    static func meetsRequirements(
        _ dependsOn: [String: Any],
        system: String = {
            let v = ProcessInfo.processInfo.operatingSystemVersion
            return "\(v.majorVersion).\(v.minorVersion)"
        }(),
        isArm: Bool = {
            #if arch(arm64)
            return true
            #else
            return false
            #endif
        }()
    ) -> Bool {
        if let architectures = dependsOn["arch"] as? [[String: Any]], !architectures.isEmpty {
            let wanted = isArm ? "arm" : "intel"
            guard architectures.contains(where: { ($0["type"] as? String) == wanted }) else { return false }
        }
        let current = Version(system)
        let major = Version(String(system.split(separator: ".").first ?? Substring(system)))
        if let macOS = dependsOn["macos"] as? [String: Any] {
            for (comparison, value) in macOS {
                let versions = ((value as? [Any]) ?? [value]).compactMap { $0 as? String }.map(Version.init)
                guard !versions.isEmpty else { continue }
                switch comparison {
                case ">=": if !versions.contains(where: { current >= $0 }) { return false }
                case "<=": if !versions.contains(where: { major <= $0 }) { return false }
                case "==": if !versions.contains(where: { major == $0 || current == $0 }) { return false }
                case ">": if !versions.contains(where: { major > $0 }) { return false }
                case "<": if !versions.contains(where: { major < $0 }) { return false }
                default: break
                }
            }
        }
        if let maximum = dependsOn["maximum_macos"] as? String, major > Version(maximum) { return false }
        return true
    }

    /// The name an `app` artifact ends up with in /Applications. A cask can rename the bundle with
    /// `target:`, either inside the list or (in newer API output) next to it.
    static func installedAppNames(_ list: [Any], outerTarget: String?) -> [String] {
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
        guard !candidates.isEmpty else { return matchByIdentifier(app) }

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

    /// For an app whose file name no cask installs: the one cask that both names the app's bundle
    /// identifier in its uninstall or zap rules **and** is recognisably about this app. This
    /// finds renamed bundles (`Foo 2.app`) and apps that arrive in an installer package, where
    /// the cask lists no `.app` at all.
    ///
    /// The identifier alone is not enough. A cask's rules also list its helpers, launch agents
    /// and sibling apps (Acrobat's rules name Distiller), so one of these must also hold: the
    /// rules name this very `.app` file as something the cask installs, or the app is named like
    /// the cask. When more than one cask qualifies, there is no match.
    private func matchByIdentifier(_ app: InstalledApp) -> Match? {
        guard let bundleID = app.bundleID?.lowercased(), bundleID.split(separator: ".").count >= 2,
              !bundleID.hasPrefix("com.apple.") else { return nil }
        let naming = casks.values.filter { cask in
            !cask.disabled && cask.evidence.contains(bundleID)
                && Self.containsIdentifier(bundleID, in: cask.evidence, exactly: true)
                && Self.isAbout(app, cask)
        }
        guard let pick = Self.preferStable(naming) else { return nil }
        return Match(cask: pick, confidence: .verified)
    }

    /// True when some cask, even a disabled one, is for a product called exactly `name`.
    func hasProduct(named name: String) -> Bool {
        func plain(_ text: String) -> String { String(text.lowercased().filter { $0.isLetter || $0.isNumber }) }
        let wanted = plain(name)
        if byAppName[name.lowercased() + ".app"] != nil { return true }
        return casks.values.contains { plain($0.token) == wanted || plain($0.displayName) == wanted }
    }

    /// True when `cask` is recognisably the cask for `app`, going by names alone.
    static func isAbout(_ app: InstalledApp, _ cask: CaskInfo) -> Bool {
        // The cask's rules remove this exact file from Applications: it is what the cask installs.
        if cask.evidence.contains("/applications/" + app.fileName.lowercased()) { return true }
        func plain(_ text: String) -> String { String(text.lowercased().filter { $0.isLetter || $0.isNumber }) }
        let name = plain(app.name)
        guard name.count >= 3 else { return false }
        let known = [cask.token.split(separator: "@").first.map(String.init) ?? cask.token, cask.displayName]
            + cask.appNames.map { ($0 as NSString).deletingPathExtension }
        return known.map(plain).contains { $0.count >= 3 && (name == $0 || name.hasPrefix($0)) }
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
    ///
    /// - Parameter exactly: Also refuse a longer dotted identifier (`com.acme.foo` in
    ///   `com.acme.foo.helper`). A dot may then only be followed by a file ending that cask rules
    ///   use (`.plist`, `.savedState`, `.sfl`, `.binarycookies`) or a `*` wildcard. Used when the
    ///   identifier is the only thing tying an app to a cask.
    static func containsIdentifier(_ identifier: String, in text: String, exactly: Bool = false) -> Bool {
        let endings = ["plist", "savedstate", "sfl", "binarycookies", "*"]
        var searchRange = text.startIndex..<text.endIndex
        while let range = text.range(of: identifier, range: searchRange) {
            let before = range.lowerBound == text.startIndex ? nil : text[text.index(before: range.lowerBound)]
            let after = range.upperBound == text.endIndex ? nil : text[range.upperBound]
            let cleanStart = before.map { !($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") } ?? true
            var cleanEnd = after.map { !($0.isLetter || $0.isNumber || $0 == "-") } ?? true
            if cleanEnd, exactly, after == "." {
                let rest = text[text.index(after: range.upperBound)...]
                cleanEnd = endings.contains { rest.hasPrefix($0) }
            }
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
