import Foundation

/// New versions announced in the news feed (RSS or Atom) of an app's own website.
///
/// Many developers publish releases only on their site. A page made for people can't be read
/// reliably, and some sites deliberately keep programs away from theirs, but a news feed is made
/// for programs to read. It names versions, never a file to install, so an app found this way is
/// check-only.
///
/// Three things must hold before a feed counts as an app's:
/// 1. the website is the one in the app's bundle identifier (`org.example.app` → `example.org`)
///    **and** the app itself contains an `https` address there;
/// 2. the site's front page names the feed, and the feed is on the same site;
/// 3. the feed has announced the very version that is installed, under exactly the name the app
///    gives itself ("FileZilla Client 3.72.1 released" is not about FileZilla Server).
enum NewsFeed {
    struct Entry: Hashable, Sendable {
        var title: String
        var link: String?
    }

    struct Release: Hashable, Sendable {
        var version: String
        /// The announcement's own page when it is on the developer's site, else the front page.
        var page: URL
    }

    struct FeedError: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    /// Larger answers than this are not a front page or a news feed.
    private static let largestAnswer = 8 * 1024 * 1024

    // MARK: - Pure helpers

    /// The domains a bundle identifier stands for: `org.example.app` → `example.org`, and for
    /// country domains with a second level also `uk.co.example.app` → `example.co.uk`.
    static func domains(forBundleID bundleID: String?) -> [String] {
        let labels = (bundleID ?? "").lowercased().split(separator: ".").map(String.init)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
        guard labels.count >= 3, labels.allSatisfy({ $0.unicodeScalars.allSatisfy(allowed.contains) || $0 == labels.last }) else { return [] }
        // Hosts shared by many developers say nothing about one of them.
        let shared = ["com.apple", "com.github", "io.github", "com.gitlab", "io.gitlab", "net.sourceforge", "com.google"]
        guard !shared.contains(labels.prefix(2).joined(separator: ".")) else { return [] }
        var found = ["\(labels[1]).\(labels[0])"]
        if labels.count >= 4, labels[0].count == 2, labels[1].count <= 3 {
            found.append("\(labels[2]).\(labels[1]).\(labels[0])")
        }
        return found
    }

    static func isOn(_ domain: String, _ url: URL) -> Bool {
        guard url.isSecureWeb, let host = url.host?.lowercased() else { return false }
        return host == domain || host.hasSuffix("." + domain)
    }

    /// The feeds a page names in its `<link rel="alternate">` tags, as far as they are on `domain`.
    static func feeds(inHTML html: String, page: URL, domain: String) -> [URL] {
        var found: [URL] = []
        var search = html.startIndex..<html.endIndex
        while let tag = html.range(of: "<link\\b[^>]*>", options: [.regularExpression, .caseInsensitive], range: search) {
            search = tag.upperBound..<html.endIndex
            let text = String(html[tag])
            guard attribute("rel", in: text)?.lowercased().split(separator: " ").contains("alternate") == true,
                  let type = attribute("type", in: text)?.lowercased(),
                  type.hasPrefix("application/atom+xml") || type.hasPrefix("application/rss+xml"),
                  let href = attribute("href", in: text)?.replacingOccurrences(of: "&amp;", with: "&"),
                  let url = URL(string: href, relativeTo: page)?.absoluteURL,
                  isOn(domain, url), !found.contains(url) else { continue }
            found.append(url)
        }
        return found
    }

    private static func attribute(_ name: String, in tag: String) -> String? {
        guard let hit = tag.range(of: "\\s\(name)\\s*=\\s*(\"[^\"]*\"|'[^']*')", options: [.regularExpression, .caseInsensitive]),
              let quote = tag[hit].firstIndex(where: { $0 == "\"" || $0 == "'" }) else { return nil }
        return String(tag[tag.index(after: quote)..<tag.index(before: hit.upperBound)]).trimmingCharacters(in: .whitespaces)
    }

    /// The version a title announces for a product called exactly `name`, or nil when it is about
    /// something else: another product, a beta, or an article that merely mentions a version.
    static func version(announcedBy title: String, for name: String) -> String? {
        let words = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let wanted = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !wanted.isEmpty else { return nil }
        let pattern = "^\(NSRegularExpression.escapedPattern(for: wanted)),? (?:version |v)?([0-9]+(?:\\.[0-9]+)+)"
            + "(?: (?:is |has been )?(?:now )?(?:released|available|out))?[.!]?$"
        guard let expression = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = expression.firstMatch(in: words, range: NSRange(words.startIndex..., in: words)),
              let range = Range(match.range(at: 1), in: words) else { return nil }
        return String(words[range])
    }

    /// Every version `entries` announce for a product with one of `names`.
    static func releases(in entries: [Entry], names: [String], domain: String) -> [Release] {
        guard let front = URL(string: "https://\(domain)/") else { return [] }
        return entries.compactMap { entry in
            guard let version = names.lazy.compactMap({ version(announcedBy: entry.title, for: $0) }).first else { return nil }
            let link = entry.link.flatMap { URL(string: $0, relativeTo: front)?.absoluteURL }
            return Release(version: version, page: link.flatMap { isOn(domain, $0) ? $0 : nil } ?? front)
        }
    }

    static func newest(_ releases: [Release]) -> Release? {
        releases.max { Version($0.version) < Version($1.version) }
    }

    /// Nil when `data` isn't a complete RSS or Atom document, so a web page served in a feed's
    /// place is a failure and not "no news".
    static func parse(_ data: Data) -> [Entry]? {
        let delegate = Parser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse(), delegate.isFeed else { return nil }
        return delegate.entries
    }

    private final class Parser: NSObject, XMLParserDelegate {
        var entries: [Entry] = []
        var isFeed = false
        private var path: [String] = []
        private var current: Entry?
        private var text = ""

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String]) {
            if path.isEmpty { isFeed = ["rss", "feed", "rdf:RDF"].contains(name) }
            path.append(name)
            text = ""
            if name == "item" || name == "entry" {
                current = Entry(title: "", link: nil)
            } else if name == "link", isDirectChild, let href = attributes["href"], (attributes["rel"] ?? "alternate") == "alternate" {
                current?.link = href
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
        func parser(_ parser: XMLParser, foundCDATA block: Data) { text += String(decoding: block, as: UTF8.self) }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if name == "item" || name == "entry" {
                if let entry = current { entries.append(entry) }
                current = nil
            } else if isDirectChild, !value.isEmpty {
                // Only the entry's own title: articles can hold titles of their own inside.
                if name == "title" { current?.title = value }
                if name == "link" { current?.link = value }
            }
            text = ""
            path.removeLast()
        }

        private var isDirectChild: Bool { path.count >= 2 && ["item", "entry"].contains(path[path.count - 2]) }
    }

    // MARK: - Network

    private static func get(_ url: URL, domain: String) async throws -> (Data, URL)? {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("TrueMacUpdater", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw FeedError(message: "The website did not answer.") }
        if http.statusCode >= 500 || http.statusCode == 429 { throw FeedError(message: "The website returned HTTP \(http.statusCode).") }
        guard (200..<300).contains(http.statusCode), data.count <= largestAnswer,
              let final = http.url, isOn(domain, final) else { return nil }
        return (data, final)
    }

    private static func key(_ app: InstalledApp) -> String { "news-feed:\(app.bundleID ?? app.name)|\(app.version ?? "")" }

    /// The feed already proven to be this app's, as "<domain> <address>". The proof is a fact
    /// about the past, so it outlives the announcement dropping off the end of the feed.
    static func knownFeed(for app: InstalledApp, cache: LookupCache = .shared) -> (domain: String, feed: URL)? {
        guard let value = cache.value(key(app), maxAge: 30 * 24 * 3600) else { return nil }
        let parts = value.split(separator: " ").map(String.init)
        guard parts.count == 2, let feed = URL(string: parts[1]), isOn(parts[0], feed) else { return nil }
        return (parts[0], feed)
    }

    /// The newest version announced for `app` in its developer's news feed, or nil when no feed
    /// can be shown to be the app's. Throws when the website could not be reached.
    static func discover(_ app: InstalledApp, cache: LookupCache = .shared) async throws -> Release? {
        guard let installed = app.version, Version(installed).isComparable, !app.productNames.isEmpty else { return nil }

        if let known = knownFeed(for: app, cache: cache) {
            guard let (data, _) = try await get(known.feed, domain: known.domain), let entries = parse(data) else {
                throw FeedError(message: "Its developer’s news feed couldn’t be read.")
            }
            if let newest = newest(releases(in: entries, names: app.productNames, domain: known.domain)) {
                cache.set(key(app), "\(known.domain) \(known.feed.absoluteString)")
                return newest
            }
        } else if cache.value(key(app), maxAge: 24 * 3600) != nil {
            return nil   // Looked for, and not found, less than a day ago.
        }

        for domain in domains(forBundleID: app.bundleID) where FeedDiscovery.mentions(domain, in: app) {
            guard let front = URL(string: "https://\(domain)/"),
                  let (html, page) = try await get(front, domain: domain) else { continue }
            for feed in feeds(inHTML: String(decoding: html, as: UTF8.self), page: page, domain: domain).prefix(3) {
                guard let (data, _) = try await get(feed, domain: domain), let entries = parse(data) else { continue }
                let found = releases(in: entries, names: app.productNames, domain: domain)
                guard found.contains(where: { Version($0.version) == Version(installed) }) else { continue }
                cache.set(key(app), "\(domain) \(feed.absoluteString)")
                return newest(found)
            }
        }
        cache.set(key(app), "")
        return nil
    }
}
