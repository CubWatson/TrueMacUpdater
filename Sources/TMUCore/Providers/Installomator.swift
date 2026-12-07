import Foundation

/// Installomator's labels, used as a second catalog for apps Homebrew doesn't know.
///
/// Installomator (https://github.com/Installomator/Installomator, Apache-2.0) is a script Mac
/// administrators use to install apps. Each "label" records an app's name, where to download it,
/// and the Apple Developer team that signs it. TrueMacUpdater never runs the script. It reads the
/// labels as text and uses only the ones that are plain data: a fixed download address, or one of
/// the two helpers that mean "the newest release of this GitHub repository". Labels that work
/// out their address by running commands are ignored.
///
/// A label matches an installed app only when both the app's name and its signing team are the
/// ones the label records, and nothing is installed unless the download is signed by that team.
public struct InstallomatorCatalog: Sendable {
    /// Where a label's download address or version comes from.
    public enum Value: Hashable, Sendable {
        case literal(String)
        /// The newest release of a GitHub repository.
        case github(owner: String, repository: String)
    }

    public struct Label: Hashable, Sendable {
        /// The label's own name, e.g. `rectangle`.
        public var key: String
        /// The app's name without `.app`.
        public var appName: String
        /// `dmg`, `zip`, `pkg`, …
        public var type: String
        public var teamID: String
        public var url: Value?
        public var version: Value?
        /// A pattern the file name must end with, when a release has several files.
        public var archiveName: String?

        /// TrueMacUpdater can install this label's download itself: an app inside a plain archive
        /// at an address it can work out without running anything.
        public var isInstallable: Bool {
            ["dmg", "zip", "tbz"].contains(type) && url != nil
        }

        /// The label says enough to tell whether an installed copy is out of date.
        public var isCheckable: Bool { version != nil }
    }

    public private(set) var labels: [Label]

    public init(labels: [Label]) { self.labels = labels }

    public static let endpoint = URL(string: "https://raw.githubusercontent.com/Installomator/Installomator/main/Installomator.sh")!

    public struct LoadError: LocalizedError {
        public var message: String
        public var errorDescription: String? { message }
    }

    static var cacheURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TrueMacUpdater/installomator.sh")
    }

    /// Loads the labels, downloading them if the cached copy is older than `maxAge`. Falls back
    /// to a stale cached copy when the network is unavailable.
    public static func load(maxAge: TimeInterval = 24 * 3600) async throws -> InstallomatorCatalog {
        let cache = cacheURL
        let fm = FileManager.default
        let modified = (try? fm.attributesOfItem(atPath: cache.path))?[.modificationDate] as? Date
        func cached() -> InstallomatorCatalog? {
            guard let text = try? String(contentsOf: cache, encoding: .utf8) else { return nil }
            let catalog = InstallomatorCatalog(labels: parse(text))
            return catalog.labels.isEmpty ? nil : catalog
        }
        if let modified, Date().timeIntervalSince(modified) < maxAge, let catalog = cached() { return catalog }

        do {
            var request = URLRequest(url: endpoint, timeoutInterval: 30)
            request.setValue("TrueMacUpdater", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw LoadError(message: "server returned an error")
            }
            let catalog = InstallomatorCatalog(labels: parse(String(decoding: data, as: UTF8.self)))
            guard !catalog.labels.isEmpty else { throw LoadError(message: "unexpected format") }
            try? fm.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: cache, options: .atomic)
            return catalog
        } catch {
            if let catalog = cached() { return catalog }
            throw LoadError(message: "The Installomator label list could not be loaded (\(error.localizedDescription)).")
        }
    }

    // MARK: - Parsing

    /// Reads the labels out of Installomator's script without running any of it.
    ///
    /// Only assignments whose value is plain text (or one of the two GitHub helpers) are kept.
    /// An `if` that tests the processor type is followed for this Mac; an assignment under any
    /// other condition, in a nested `case`, or computed by a command, makes that variable
    /// unknown, and a label missing a variable it needs is dropped.
    static func parse(
        _ script: String,
        isArm: Bool = {
            #if arch(arm64)
            return true
            #else
            return false
            #endif
        }()
    ) -> [Label] {
        var labels: [Label] = []
        let lines = script.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        guard let start = lines.firstIndex(where: { $0.hasPrefix("case $label in") }) else { return [] }

        var index = start + 1
        while index < lines.count {
            let line = lines[index]
            if line.hasPrefix("esac") { break }
            guard let keys = labelKeys(line) else { index += 1; continue }
            // Collect the body up to the `;;` that closes this label (not one inside a nested case).
            var body: [String] = []
            var depth = 0
            index += 1
            while index < lines.count {
                let text = lines[index].trimmingCharacters(in: .whitespaces)
                if depth == 0, text == ";;" { break }
                if depth == 0, lines[index].hasPrefix("esac") { break }
                if text.hasPrefix("case "), text.hasSuffix(" in") { depth += 1 }
                if text == "esac", depth > 0 { depth -= 1 }
                body.append(lines[index])
                index += 1
            }
            index += 1
            if let label = label(key: keys[0], body: body, isArm: isArm) { labels.append(label) }
        }
        return labels
    }

    /// `rectangle)` or `zoom|zoomclient)` at the start of a line.
    private static func labelKeys(_ line: String) -> [String]? {
        guard line.hasSuffix(")"), let first = line.first, first.isLetter || first.isNumber else { return nil }
        let names = line.dropLast().split(separator: "|").map(String.init)
        guard !names.isEmpty, names.allSatisfy({ name in
            !name.isEmpty && name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "." }
        }) else { return nil }
        return names
    }

    private enum Parsed: Equatable {
        case literal(String)
        case github(owner: String, repository: String, helper: String)
        case unknown
    }

    private static func label(key: String, body: [String], isArm: Bool) -> Label? {
        var values: [String: Parsed] = [:]
        // One entry per open `if`: (can the condition be decided, is the current branch taken,
        // has any branch been taken).
        var conditions: [(known: Bool, active: Bool, taken: Bool)] = []
        var caseDepth = 0

        func assign(_ name: String, _ value: Parsed) {
            if caseDepth > 0 || conditions.contains(where: { !$0.known }) {
                values[name] = .unknown
            } else if conditions.allSatisfy(\.active) {
                values[name] = value
            }
        }

        for raw in body {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }

            if line.hasPrefix("case "), line.hasSuffix(" in") { caseDepth += 1; continue }
            if line == "esac" { caseDepth = max(0, caseDepth - 1); continue }

            if line.hasPrefix("if ") || line.hasPrefix("if[") {
                if line.hasSuffix("fi") || line.contains("; fi") {
                    // A whole `if … fi` on one line: whatever it assigns can't be relied on.
                    for name in assignedNames(in: line) { values[name] = .unknown }
                    continue
                }
                if let result = processorTest(line, isArm: isArm) {
                    conditions.append((known: true, active: result, taken: result))
                } else {
                    conditions.append((known: false, active: false, taken: false))
                }
                continue
            }
            if line.hasPrefix("elif ") {
                guard var top = conditions.popLast() else { continue }
                if top.known, let result = processorTest(line, isArm: isArm) {
                    top.active = result && !top.taken
                    top.taken = top.taken || result
                } else {
                    top.known = false
                    top.active = false
                }
                conditions.append(top)
                continue
            }
            if line == "else" {
                guard var top = conditions.popLast() else { continue }
                top.active = top.known && !top.taken
                top.taken = true
                conditions.append(top)
                continue
            }
            if line == "fi" { _ = conditions.popLast(); continue }

            // `appCustomVersion(){ … }` is a function, not an assignment: the label reads the
            // installed version its own way.
            if line.hasPrefix("appCustomVersion") { values["appCustomVersion"] = .unknown; continue }
            guard let (name, rhs) = assignment(line) else { continue }
            assign(name, value(rhs, known: values))
        }

        func text(_ name: String) -> String? {
            if case .literal(let value)? = values[name], !value.isEmpty { return value }
            return nil
        }
        guard let name = text("name"), let type = text("type"), let team = text("expectedTeamID"),
              team.count == 10, team.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }

        var appName = name
        if let custom = text("appName") {
            appName = custom.hasSuffix(".app") ? String(custom.dropLast(4)) : custom
        }

        func source(_ variable: String, helper: String) -> Value? {
            switch values[variable] {
            case .literal(let value)? where !value.isEmpty: return .literal(value)
            case .github(let owner, let repository, let used)? where used == helper:
                return .github(owner: owner, repository: repository)
            default: return nil
            }
        }
        var url = source("downloadURL", helper: "downloadURLFromGit")
        if case .literal(let address)? = url, URL(string: address)?.scheme?.lowercased() != "https" { url = nil }
        // A file-name pattern that could not be read makes a GitHub download ambiguous.
        var archiveName = text("archiveName")
        if values["archiveName"] == .unknown {
            archiveName = nil
            if case .github? = url { url = nil }
        }
        // Some labels compare something other than the version people see (a build number, or
        // a version they compute themselves). Their "newest version" can't be held against the
        // installed app's visible version, so such a label can't be checked.
        var version = source("appNewVersion", helper: "versionFromGit")
        if values["appCustomVersion"] != nil { version = nil }
        if let key = values["versionKey"], key != .literal("CFBundleShortVersionString") { version = nil }
        return Label(
            key: key, appName: appName, type: type, teamID: team, url: url,
            version: version, archiveName: archiveName)
    }

    /// `name=value` at the start of a line.
    private static func assignment(_ line: String) -> (String, String)? {
        guard let equals = line.firstIndex(of: "=") else { return nil }
        let name = String(line[..<equals])
        guard let first = name.first, first.isLetter || first == "_",
              name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { return nil }
        return (name, String(line[line.index(after: equals)...]))
    }

    private static func assignedNames(in line: String) -> [String] {
        var names: [String] = []
        for piece in line.split(whereSeparator: { $0 == ";" || $0 == " " }) {
            if let (name, _) = assignment(String(piece)) { names.append(name) }
        }
        return names
    }

    /// Decides `if [[ $(arch) == "arm64" ]]` and its variants for this Mac. Nil for any other test.
    private static func processorTest(_ line: String, isArm: Bool) -> Bool? {
        let compact = line.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "'", with: "")
        guard compact.contains("$(arch)") || compact.contains("$(/usr/bin/arch)") else { return nil }
        // Exactly one comparison against a processor name, nothing else in the test.
        guard !compact.contains("&&"), !compact.contains("||") else { return nil }
        let machine = isArm ? "arm64" : "i386"
        for name in ["arm64", "i386"] {
            if compact.contains("==\(name)]") || compact.contains("=\(name)]") && !compact.contains("!=\(name)]") {
                return machine == name
            }
            if compact.contains("!=\(name)]") { return machine != name }
        }
        return nil
    }

    private static func value(_ raw: String, known: [String: Parsed]) -> Parsed {
        var text = raw.trimmingCharacters(in: .whitespaces)

        // $(downloadURLFromGit owner repo) and $(versionFromGit owner repo), quoted or not.
        var call = text
        if call.hasPrefix("\""), call.hasSuffix("\""), call.count >= 2 { call = String(call.dropFirst().dropLast()) }
        if call.hasPrefix("$("), call.hasSuffix(")") {
            let words = call.dropFirst(2).dropLast().split(separator: " ").map {
                $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            }
            if words.count == 3, ["downloadURLFromGit", "versionFromGit"].contains(words[0]),
               words[1...].allSatisfy({ part in
                   !part.isEmpty && part.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." }
               }) {
                return .github(owner: words[1], repository: words[2], helper: words[0])
            }
        }
        if text.contains("$(") || text.contains("`") { return .unknown }

        // Strip one pair of quotes; anything after the closing quote must be only a comment.
        if let quote = text.first, quote == "\"" || quote == "'" {
            let rest = text.dropFirst()
            guard let close = rest.firstIndex(of: quote) else { return .unknown }
            let after = rest[rest.index(after: close)...].trimmingCharacters(in: .whitespaces)
            guard after.isEmpty || after.hasPrefix("#") else { return .unknown }
            let inner = String(rest[..<close])
            if quote == "'" { return .literal(inner) }
            // Inside double quotes the shell turns `\\` into one backslash.
            text = inner.replacingOccurrences(of: "\\\\", with: "\\")
        } else {
            // Unquoted: the value ends at the first space.
            if let space = text.firstIndex(of: " ") {
                let after = text[space...].trimmingCharacters(in: .whitespaces)
                guard after.isEmpty || after.hasPrefix("#") else { return .unknown }
                text = String(text[..<space])
            }
        }
        guard text.contains("$") else { return .literal(text) }

        // Substitute ${name} and $name from values already known to be plain text.
        var result = ""
        var rest = Substring(text)
        while let dollar = rest.firstIndex(of: "$") {
            result += rest[..<dollar]
            var after = rest[rest.index(after: dollar)...]
            let name: String
            if after.first == "{" {
                guard let close = after.firstIndex(of: "}") else { return .unknown }
                name = String(after[after.index(after: after.startIndex)..<close])
                after = after[after.index(after: close)...]
            } else {
                let end = after.firstIndex(where: { !($0.isLetter || $0.isNumber || $0 == "_") }) ?? after.endIndex
                name = String(after[..<end])
                after = after[end...]
            }
            guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }),
                  case .literal(let replacement)? = known[name] else { return .unknown }
            result += replacement
            rest = after
        }
        result += rest
        return .literal(result)
    }

    // MARK: - Matching

    /// The label for `app`: same name and same signing team. Nil when no label fits, when the
    /// app isn't signed by an identified developer, or when several different labels fit.
    public func match(_ app: InstalledApp) -> Label? {
        guard let team = app.teamID else { return nil }
        let wanted = GitHubReleases.normalize(app.name)
        guard !wanted.isEmpty else { return nil }
        var fits = labels.filter { $0.teamID == team && GitHubReleases.normalize($0.appName) == wanted && $0.isCheckable }
        if fits.count > 1 {
            // The same app under two label names is still one answer.
            var distinct: [Label] = []
            for label in fits where !distinct.contains(where: { $0.url == label.url && $0.version == label.version && $0.type == label.type }) {
                distinct.append(label)
            }
            fits = distinct
        }
        if fits.count > 1 {
            // A label that pins a fixed version would say "up to date" forever once a newer
            // major version has its own label: one that reads the live version is better.
            let live = fits.filter { if case .github? = $0.version { return true } else { return false } }
            if !live.isEmpty { fits = live }
        }
        if fits.count > 1, let exact = fits.first(where: { $0.key == wanted }) { return exact }
        return fits.count == 1 ? fits[0] : nil
    }

    // MARK: - Checking

    /// Asks the label's source whether a newer version than the installed one exists.
    /// Returns nil when the label can't say (its version can't be worked out).
    public func check(_ label: Label, for app: InstalledApp) async throws -> Finding? {
        guard let installed = app.version, Version(installed).isComparable else { return nil }

        var release: GitHubReleases.Release?
        let newest: String
        switch label.version {
        case .literal(let version)?: newest = version
        case .github(let owner, let repository)?:
            guard let found = try await GitHubReleases.latest("\(owner)/\(repository)") else { return nil }
            release = found
            newest = found.version
        case nil: return nil
        }
        guard Version(newest).isComparable else { return nil }
        guard Version(newest) > Version(installed) else { return .current }

        var address: URL?
        var page: URL? = release?.page
        switch label.url {
        case .literal(let text)?:
            address = URL(string: text)
            page = page ?? address
        case .github(let owner, let repository)?:
            // The download must come from the same release the version was read from.
            var from = release
            if from == nil || from?.repository.lowercased() != "\(owner)/\(repository)".lowercased() {
                from = try await GitHubReleases.latest("\(owner)/\(repository)")
            }
            if let from {
                page = page ?? from.page
                if from.version == newest || release == nil {
                    address = Self.pickAsset(try await GitHubReleases.assets(of: from), label: label)
                }
            }
        case nil: break
        }

        if label.isInstallable, let address, address.scheme?.lowercased() == "https" {
            return .update(Download(
                url: address, version: newest, expectedTeamID: label.teamID,
                origin: .installomator(label: label.key)))
        }
        if let page { return .notice(version: newest, page: page) }
        return nil
    }

    /// The file Installomator itself would take from a release: the first whose name ends with
    /// the label's file-name pattern, or with its archive type when it has no pattern.
    static func pickAsset(_ assets: [URL], label: Label) -> URL? {
        let kind = label.type == "pkgInDmg" ? "dmg" : (label.type == "pkgInZip" ? "zip" : label.type)
        if let pattern = label.archiveName, !pattern.isEmpty {
            let expression = try? NSRegularExpression(pattern: pattern + "$", options: [.caseInsensitive])
            return assets.first { url in
                let path = url.path
                if let expression {
                    return expression.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil
                }
                return path.lowercased().hasSuffix(pattern.lowercased())
            }
        }
        let ofKind = assets.filter { $0.path.lowercased().hasSuffix("." + kind) }
        if ofKind.count <= 1 { return ofKind.first }
        // Several files of the right type and no pattern to choose by: take the one for this
        // Mac's processor if that is clear, rather than whichever happens to be listed first.
        return GitHubReleases.pickMacAsset(ofKind, appName: label.appName, isArm: AppResolver.isArm, kinds: [kind])
    }
}
