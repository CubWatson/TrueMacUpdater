import Foundation

/// Finds update addresses an app keeps somewhere other than `SUFeedURL` in its Info.plist.
public enum FeedDiscovery {
    /// Executables larger than this are not searched; it would cost more than it finds.
    static let largestExecutable = 400 * 1024 * 1024

    /// A Sparkle feed for an app that has Sparkle's public key but no feed in its Info.plist.
    ///
    /// Sparkle lets an app set its feed in code, in which case the address lives in the app's
    /// saved settings or only inside its executable. Either place is weaker evidence than the
    /// signed Info.plist, so a feed found here is used **only** when the app also carries
    /// `SUPublicEDKey`: every download must then verify against that key, which sits inside the
    /// signed bundle, so a wrong or tampered address can at worst fail to produce an update.
    public static func sparkleFeed(for app: InstalledApp) -> URL? {
        guard app.sparkleFeed == nil, Sparkle.edKey(app.sparklePublicKey) != nil else { return nil }
        if let domain = app.sparkleDefaultsDomain, let saved = savedSparkleFeed(domain: domain) { return saved }
        guard let executable = app.executablePath, let data = mapped(executable) else { return nil }
        let feeds = appcastURLs(in: data)
        return feeds.count == 1 ? feeds[0] : nil
    }

    /// `SUFeedURL` from an app's saved settings (where Sparkle's `setFeedURL:` puts it).
    static func savedSparkleFeed(domain: String) -> URL? {
        guard let value = CFPreferencesCopyAppValue("SUFeedURL" as CFString, domain as CFString) as? String else { return nil }
        return secureURL(value)
    }

    /// Every distinct `https` address in `data` that looks like a Sparkle appcast.
    static func appcastURLs(in data: Data) -> [URL] {
        urls(in: data, containing: "appcast").filter { url in
            let path = url.path.lowercased()
            return path.hasSuffix(".xml") || path.hasSuffix("appcast") || path.hasSuffix(".rss") || path.hasSuffix(".php")
        }
    }

    /// `owner/name` for every GitHub repository address in `data`.
    static func gitHubRepositories(in data: Data) -> [String] {
        var found: [String] = []
        for url in urls(in: data, containing: "github.com/") where url.host?.lowercased() == "github.com" {
            let parts = url.path.split(separator: "/").map(String.init)
            guard parts.count >= 2 else { continue }
            let name = parts[1].hasSuffix(".git") ? String(parts[1].dropLast(4)) : parts[1]
            let repository = "\(parts[0])/\(name)"
            if !name.isEmpty, !found.contains(where: { $0.lowercased() == repository.lowercased() }) { found.append(repository) }
        }
        return found
    }

    /// GitHub repositories named anywhere in the app's Info.plist or main executable.
    public static func gitHubRepositories(mentionedBy app: InstalledApp) -> [String] {
        var found: [String] = []
        let plist = URL(fileURLWithPath: app.path).appendingPathComponent("Contents/Info.plist")
        if let data = try? Data(contentsOf: plist) { found += gitHubRepositories(in: data) }
        if let executable = app.executablePath, let data = mapped(executable) {
            for repository in gitHubRepositories(in: data)
            where !found.contains(where: { $0.lowercased() == repository.lowercased() }) {
                found.append(repository)
            }
        }
        return found
    }

    /// True when the app's Info.plist or main executable holds an `https` address on `domain`
    /// itself or its `www.` host.
    static func mentions(_ domain: String, in app: InstalledApp) -> Bool {
        func holds(_ data: Data) -> Bool {
            urls(in: data, containing: domain).contains { ["\(domain)", "www.\(domain)"].contains($0.host?.lowercased()) }
        }
        let plist = URL(fileURLWithPath: app.path).appendingPathComponent("Contents/Info.plist")
        if let data = try? Data(contentsOf: plist), holds(data) { return true }
        guard let executable = app.executablePath, let data = mapped(executable) else { return false }
        return holds(data)
    }

    /// True when the program of `app` (its main executable, or an Electron app's `app.asar`)
    /// contains `name` as a word of its own.
    static func program(of app: InstalledApp, names name: String) -> Bool {
        let archive = (app.path as NSString).appendingPathComponent("Contents/Resources/app.asar")
        return [app.executablePath, archive].compactMap { $0 }.contains { path in
            mapped(path).map { contains(name, in: $0) } ?? false
        }
    }

    /// Whole words only: "Foo" is not in "FooHelper" or "MyFoo".
    static func contains(_ name: String, in data: Data) -> Bool {
        guard name.count >= 5 else { return false }   // Shorter names turn up by chance.
        func isWord(_ byte: UInt8) -> Bool {
            (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) || byte == 0x5F
        }
        let wanted = Data(name.utf8)
        var from = data.startIndex
        while let hit = data.range(of: wanted, in: from..<data.endIndex) {
            let before = hit.lowerBound > data.startIndex && isWord(data[hit.lowerBound - 1])
            let after = hit.upperBound < data.endIndex && isWord(data[hit.upperBound])
            if !before, !after { return true }
            from = hit.upperBound
        }
        return false
    }

    // MARK: - Scanning bytes for addresses

    private static func mapped(_ path: String) -> Data? {
        let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int ?? 0
        guard size > 0, size <= largestExecutable else { return nil }
        return try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
    }

    /// Distinct `https://…` addresses in `data` that contain `needle`, in order of appearance.
    /// Works on raw bytes, so it reads addresses compiled into a program as well as text files.
    static func urls(in data: Data, containing needle: String) -> [URL] {
        let needleBytes = Data(needle.utf8)
        let scheme = Array("https://".utf8)
        var found: [URL] = []
        var seen = Set<String>()
        var from = data.startIndex

        func isAddressByte(_ byte: UInt8) -> Bool {
            // Printable ASCII except the characters that end an address in practice.
            byte > 0x20 && byte < 0x7F && byte != UInt8(ascii: "\"") && byte != UInt8(ascii: "'")
                && byte != UInt8(ascii: "<") && byte != UInt8(ascii: ">") && byte != UInt8(ascii: "`")
                && byte != UInt8(ascii: "\\") && byte != UInt8(ascii: "{") && byte != UInt8(ascii: "}")
                && byte != UInt8(ascii: "(") && byte != UInt8(ascii: ")") && byte != UInt8(ascii: ",")
        }

        while from < data.endIndex, let hit = data.range(of: needleBytes, in: from..<data.endIndex) {
            from = hit.upperBound
            // Walk back to the start of the run of address characters around the hit.
            var start = hit.lowerBound
            let floor = max(data.startIndex, hit.lowerBound - 300)
            while start > floor, isAddressByte(data[start - 1]) { start -= 1 }
            var end = hit.upperBound
            let ceiling = min(data.endIndex, hit.upperBound + 300)
            while end < ceiling, isAddressByte(data[end]) { end += 1 }

            let run = Array(data[start..<end])
            // The address starts at the last "https://" at or before the hit.
            let hitOffset = hit.lowerBound - start
            var schemeAt: Int?
            var index = 0
            while index + scheme.count <= run.count, index <= hitOffset {
                if Array(run[index..<(index + scheme.count)]) == scheme { schemeAt = index }
                index += 1
            }
            guard let schemeAt else { continue }
            var text = String(decoding: run[schemeAt...], as: UTF8.self)
            while let last = text.last, ".;:!?".contains(last) { text.removeLast() }
            guard seen.insert(text).inserted, let url = secureURL(text) else { continue }
            found.append(url)
            from = max(from, end)
        }
        return found
    }

    private static func secureURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.isSecureWeb else { return nil }
        return url
    }
}
