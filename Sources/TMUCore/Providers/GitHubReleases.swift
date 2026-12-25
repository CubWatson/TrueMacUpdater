import Foundation

/// Releases of public GitHub repositories, read from GitHub's ordinary web pages.
///
/// The web pages are used on purpose: GitHub's API allows only 60 requests an hour without an
/// account, and TrueMacUpdater must work without one.
public enum GitHubReleases {
    public struct Release: Hashable, Sendable {
        /// `owner/name`.
        public var repository: String
        public var tag: String
        /// The release's page on GitHub.
        public var page: URL
        /// The version the tag stands for: `v1.3.18.6` → `1.3.18.6`.
        public var version: String { GitHubReleases.version(fromTag: tag) }
    }

    public struct LookupError: LocalizedError {
        public var message: String
        public var errorDescription: String? { message }
    }

    private static let host = "https://github.com"

    // MARK: - Pure helpers

    /// `v1.3.18.6` → `1.3.18.6`, `release-2.0` → `2.0`, `v1.2.3-mac` → `1.2.3`. A tag with no
    /// digit is returned unchanged.
    ///
    /// Words that name a platform or say "this is the real release" are not part of the version.
    /// Left in, `1.2.3-mac` would sort above the installed `1.2.3` and be offered for ever.
    /// Words that do change the order (`beta`, `rc1`) stay.
    static func version(fromTag tag: String) -> String {
        guard let firstDigit = tag.firstIndex(where: \.isNumber) else { return tag }
        var version = String(tag[firstDigit...])
        let label = "[-_.+ ]?(macos|mac|osx|darwin|universal|arm64|aarch64|x86_64|x64|release|stable|final|ga)$"
        while let range = version.range(of: label, options: [.regularExpression, .caseInsensitive]),
              range.lowerBound > version.startIndex {
            version.removeSubrange(range)
        }
        return version
    }

    /// The release a `…/releases/latest` request ended up at, or nil when it did not end at a
    /// release (a repository with no releases is sent to its empty release list).
    static func release(fromFinalURL url: URL, repository: String) -> Release? {
        guard url.isSecureWeb, url.host?.lowercased() == "github.com" else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count >= 5, parts[2] == "releases", parts[3] == "tag" else { return nil }
        let tag = parts[4...].joined(separator: "/")
        guard !tag.isEmpty else { return nil }
        // Use the owner and name GitHub answered with: a renamed repository is redirected.
        return Release(repository: "\(parts[0])/\(parts[1])", tag: tag, page: url)
    }

    /// Download addresses in the HTML of a release's asset list.
    static func assets(inHTML html: String, repository: String) -> [URL] {
        var found: [URL] = []
        var seen = Set<String>()
        let marker = "href=\""
        var search = html.startIndex..<html.endIndex
        while let start = html.range(of: marker, range: search) {
            guard let end = html[start.upperBound...].firstIndex(of: "\"") else { break }
            let link = html[start.upperBound..<end].replacingOccurrences(of: "&amp;", with: "&")
            search = end..<html.endIndex
            guard link.hasPrefix("/"), link.contains("/releases/download/"),
                  link.lowercased().hasPrefix("/" + repository.lowercased() + "/"),
                  seen.insert(link).inserted, let url = URL(string: host + link) else { continue }
            found.append(url)
        }
        return found
    }

    /// Picks the one download for this Mac out of a release's files, or nil when it isn't clear
    /// which one that is.
    ///
    /// - Parameters:
    ///   - appName: When some files carry the app's name, only those are considered.
    ///   - kinds: The file types to consider, most wanted first.
    static func pickMacAsset(_ assets: [URL], appName: String, isArm: Bool, kinds: [String] = ["dmg", "zip"]) -> URL? {
        func name(_ url: URL) -> String { url.lastPathComponent.lowercased() }
        func kind(_ url: URL) -> String { url.pathExtension.lowercased() }
        /// True when `mark` appears in the name as a word of its own: not followed or preceded
        /// by another letter ("intel" in "App-intel.dmg", but not in "IntelliJ.dmg").
        func has(_ mark: String, _ url: URL) -> Bool {
            let file = name(url)
            var search = file.startIndex..<file.endIndex
            while let hit = file.range(of: mark, range: search) {
                let before = hit.lowerBound == file.startIndex ? nil : file[file.index(before: hit.lowerBound)]
                let after = hit.upperBound == file.endIndex ? nil : file[hit.upperBound]
                if !(before?.isLetter ?? false), !(after?.isLetter ?? false) { return true }
                search = hit.upperBound..<file.endIndex
            }
            return false
        }
        func hasAny(_ marks: [String], _ url: URL) -> Bool { marks.contains { has($0, url) } }

        let notForMac = ["windows", "win", "linux", "exe", "msi", "deb", "rpm", "appimage",
                         "dsym", "dsyms", "symbols", "source", "src", "android"]
        var candidates = assets.filter { kinds.contains(kind($0)) && !hasAny(notForMac, $0) }
        let wanted = normalize(appName)
        let named = candidates.filter { normalize(name($0)).contains(wanted) }
        if !wanted.isEmpty, !named.isEmpty { candidates = named }

        let armMarks = ["arm64", "aarch64", "apple-silicon", "applesilicon", "apple_silicon", "silicon", "arm"]
        let intelMarks = ["x86_64", "x86-64", "x64", "amd64", "intel", "x86"]
        let universal = candidates.filter { has("universal", $0) }
        let native = candidates.filter { hasAny(isArm ? armMarks : intelMarks, $0) && !has("universal", $0) }
        let unmarked = candidates.filter { !hasAny(armMarks, $0) && !hasAny(intelMarks, $0) && !has("universal", $0) }
        for tier in [native, universal, unmarked] where !tier.isEmpty {
            for wantedKind in kinds {
                let group = tier.filter { kind($0) == wantedKind }
                if !group.isEmpty { return group.count == 1 ? group[0] : nil }
            }
        }
        return nil
    }

    /// Lower-cased with spaces and punctuation removed, for comparing names loosely.
    static func normalize(_ text: String) -> String {
        String(text.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    /// The repositories that could plausibly be `app`'s, most likely first.
    ///
    /// A candidate needs two things: the repository is named like the app, and its **owner is
    /// named in a GitHub address inside the app itself** (`mentioned`): either that very
    /// repository, or another one of the same owner (Aseprite's executable links to
    /// `aseprite/api`, which makes `aseprite/aseprite` a candidate). The vendor part of the
    /// bundle identifier alone is not enough: anyone can register a GitHub account with that
    /// name, and asking GitHub about it would also reveal the names of private, in-house apps.
    /// Being a candidate is not proof; `discover` still checks the release history.
    static func candidates(for app: InstalledApp, mentioned: [String]) -> [String] {
        var names: [String] = []
        for raw in [app.name, app.bundleID?.split(separator: ".").last.map(String.init)].compactMap({ $0 }) {
            for variant in [raw.replacingOccurrences(of: " ", with: ""), raw.replacingOccurrences(of: " ", with: "-")] {
                if !variant.isEmpty, !names.contains(where: { $0.lowercased() == variant.lowercased() }) { names.append(variant) }
            }
        }
        let wanted = Set(names.map(normalize))

        var result: [String] = []
        func add(_ repository: String) {
            if !result.contains(where: { $0.lowercased() == repository.lowercased() }) { result.append(repository) }
        }
        // Named in the app itself, and named like the app.
        for repository in mentioned {
            let parts = repository.split(separator: "/")
            if parts.count == 2, wanted.contains(normalize(String(parts[1]))) { add(repository) }
        }
        // Other repositories of an owner the app mentions, named like the app. The vendor in
        // the bundle identifier goes first when the app mentions it.
        var owners: [String] = []
        func addOwner(_ owner: String) {
            if !owners.contains(where: { $0.lowercased() == owner.lowercased() }) { owners.append(owner) }
        }
        let mentionedOwners = mentioned.compactMap { $0.split(separator: "/").first.map(String.init) }
        if let labels = app.bundleID?.split(separator: ".").map(String.init), labels.count >= 2 {
            let hosted = ["com.github", "io.github"].contains(labels.prefix(2).joined(separator: ".").lowercased())
            let vendor = hosted ? (labels.count >= 3 ? labels[2] : nil) : labels[1]
            if let vendor, let named = mentionedOwners.first(where: { $0.lowercased() == vendor.lowercased() }) { addOwner(named) }
        }
        mentionedOwners.forEach(addOwner)
        for owner in owners where owner.range(of: "^[A-Za-z0-9-]+$", options: .regularExpression) != nil {
            for name in names where name.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil {
                add("\(owner)/\(name)")
            }
        }
        return Array(result.prefix(4))
    }

    // MARK: - Network

    private static func request(_ path: String, method: String) -> URLRequest? {
        guard let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: host + encoded) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = method
        request.setValue("TrueMacUpdater", forHTTPHeaderField: "User-Agent")
        return request
    }

    /// The newest full release of `repository` (`owner/name`), or nil when it has none.
    /// Throws when GitHub could not be reached, so "no release" and "no answer" stay distinct.
    public static func latest(_ repository: String) async throws -> Release? {
        let key = "github-latest:\(repository.lowercased())"
        if let cached = LookupCache.shared.value(key, maxAge: 30 * 60) {
            guard !cached.isEmpty, let url = URL(string: cached) else { return nil }
            return release(fromFinalURL: url, repository: repository)
        }
        guard let request = request("/\(repository)/releases/latest", method: "HEAD") else { return nil }
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw LookupError(message: "GitHub did not answer.") }
        if http.statusCode == 404 {
            LookupCache.shared.set(key, "")
            return nil
        }
        guard (200..<300).contains(http.statusCode), let final = http.url else {
            throw LookupError(message: "GitHub returned HTTP \(http.statusCode).")
        }
        let release = release(fromFinalURL: final, repository: repository)
        LookupCache.shared.set(key, release?.page.absoluteString ?? "")
        return release
    }

    /// True when `repository` has a release tagged exactly `tag`.
    static func tagExists(_ repository: String, tag: String) async throws -> Bool {
        guard let request = request("/\(repository)/releases/tag/\(tag)", method: "HEAD") else { return false }
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw LookupError(message: "GitHub did not answer.") }
        if http.statusCode == 404 { return false }
        guard (200..<300).contains(http.statusCode) else {
            throw LookupError(message: "GitHub returned HTTP \(http.statusCode).")
        }
        return true
    }

    /// The files attached to a release.
    public static func assets(of release: Release) async throws -> [URL] {
        guard let request = request("/\(release.repository)/releases/expanded_assets/\(release.tag)", method: "GET") else { return [] }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw LookupError(message: "GitHub's file list for \(release.tag) could not be read.")
        }
        return assets(inHTML: String(decoding: data, as: UTF8.self), repository: release.repository)
    }

    private static func repositoryKey(_ app: InstalledApp, installed: String) -> String {
        "github-repo:\(app.bundleID ?? app.name)|\(installed)"
    }

    /// The repository `discover` already settled on for this app and version, if it is remembered.
    /// Lets a later check say "GitHub couldn't be reached" rather than "no known source".
    static func knownRepository(for app: InstalledApp) -> String? {
        guard let installed = app.version else { return nil }
        guard let cached = LookupCache.shared.value(repositoryKey(app, installed: installed), maxAge: 24 * 3600),
              !cached.isEmpty else { return nil }
        return cached
    }

    /// Finds the GitHub repository whose releases are `app`'s versions, and its newest release.
    ///
    /// The proof asked for, beyond `candidates`' naming rules, is in the release history: the
    /// repository must have published the very version that is installed (as its newest release,
    /// or under the tag `v<version>` or `<version>`).
    public static func discover(_ app: InstalledApp, mentioned: [String]) async throws -> Release? {
        guard let installed = app.version, Version(installed).isComparable else { return nil }
        let key = repositoryKey(app, installed: installed)
        if let cached = LookupCache.shared.value(key, maxAge: 24 * 3600) {
            return cached.isEmpty ? nil : try await latest(cached)
        }
        for candidate in candidates(for: app, mentioned: mentioned) {
            guard let newest = try await latest(candidate), Version(newest.version).isComparable else { continue }
            var published = Version(newest.version) == Version(installed)
            if !published { published = try await tagExists(newest.repository, tag: "v" + installed) }
            if !published { published = try await tagExists(newest.repository, tag: installed) }
            guard published else { continue }
            LookupCache.shared.set(key, newest.repository)
            return newest
        }
        LookupCache.shared.set(key, "")
        return nil
    }
}
