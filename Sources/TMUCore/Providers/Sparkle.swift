import CryptoKit
import Foundation

/// Updates for apps that publish a Sparkle "appcast" feed and that Homebrew does not know about.
///
/// Sparkle is the updater built into most independently distributed Mac apps. TrueMacUpdater reads the same
/// feed the app would, and installs the same download, after verifying it the same two ways Sparkle
/// does: the developer's EdDSA signature and the Apple code-signing identity.
public enum Sparkle {
    public struct SparkleError: LocalizedError {
        public var message: String
        public var errorDescription: String? { message }
        init(_ message: String) { self.message = message }
    }

    // MARK: - Checking

    struct FeedItem: Hashable {
        var build: String?
        var shortVersion: String?
        var url: String?
        var edSignature: String?
        var length: Int64?
        var minimumSystemVersion: String?
        var channel: String?
        var os: String?
    }

    /// Returns the newest update the app's feed offers for this Mac, or nil if the app is current.
    public static func check(_ app: InstalledApp) async throws -> SparkleUpdate? {
        guard let feed = app.sparkleFeed else { return nil }
        var request = URLRequest(url: feed, timeoutInterval: 20)
        request.setValue("TrueMacUpdater Sparkle/2", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw SparkleError("The update feed returned HTTP \(http.statusCode).")
        }
        return newestUpdate(in: parseFeed(data), for: app, feedURL: feed)
    }

    static func newestUpdate(
        in items: [FeedItem], for app: InstalledApp, feedURL: URL,
        systemVersion: String = currentSystemVersion()
    ) -> SparkleUpdate? {
        let system = Version(systemVersion)
        let eligible = items.filter { item in
            guard item.url != nil, item.channel == nil else { return false }   // default channel only
            if let os = item.os, os.lowercased() != "macos" { return false }
            if let minimum = item.minimumSystemVersion, Version(minimum) > system { return false }
            return item.build != nil || item.shortVersion != nil
        }

        func sortKey(_ item: FeedItem) -> Version { Version(item.build ?? item.shortVersion ?? "0") }
        guard let best = eligible.max(by: { sortKey($0) < sortKey($1) }),
              let urlString = best.url,
              let url = URL(string: urlString, relativeTo: feedURL)?.absoluteURL else { return nil }

        // Sparkle's own rule: compare the feed's build number with the app's CFBundleVersion.
        let isNewer: Bool
        if let feedBuild = best.build, let installedBuild = app.build {
            isNewer = Version(feedBuild) > Version(installedBuild)
        } else if let feedShort = best.shortVersion, let installedShort = app.version {
            isNewer = Version(feedShort) > Version(installedShort)
        } else {
            isNewer = false
        }
        guard isNewer else { return nil }

        return SparkleUpdate(
            downloadURL: url,
            build: best.build ?? best.shortVersion ?? "",
            shortVersion: best.shortVersion ?? best.build ?? "",
            edSignature: best.edSignature,
            expectedLength: best.length
        )
    }

    static func currentSystemVersion() -> String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    static func parseFeed(_ data: Data) -> [FeedItem] {
        let delegate = FeedParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.items
    }

    private final class FeedParser: NSObject, XMLParserDelegate {
        var items: [FeedItem] = []
        private var current: FeedItem?
        private var text = ""
        private var deltaDepth = 0

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String]) {
            text = ""
            switch name {
            case "item":
                current = FeedItem()
            case "sparkle:deltas":
                deltaDepth += 1
            case "enclosure" where deltaDepth == 0 && current != nil:
                // Full-size download only; binary deltas inside <sparkle:deltas> are ignored.
                current?.url = attributes["url"]
                current?.edSignature = attributes["sparkle:edSignature"]
                current?.length = attributes["length"].flatMap(Int64.init)
                current?.os = attributes["sparkle:os"]
                if let build = attributes["sparkle:version"] { current?.build = build }
                if let short = attributes["sparkle:shortVersionString"] { current?.shortVersion = short }
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?,
                    qualifiedName: String?) {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch name {
            case "sparkle:deltas":
                deltaDepth -= 1
            case "item":
                if let item = current { items.append(item) }
                current = nil
            case "sparkle:version" where deltaDepth == 0 && !value.isEmpty:
                current?.build = value
            case "sparkle:shortVersionString" where deltaDepth == 0 && !value.isEmpty:
                current?.shortVersion = value
            case "sparkle:minimumSystemVersion" where !value.isEmpty:
                current?.minimumSystemVersion = value
            case "sparkle:channel" where !value.isEmpty:
                current?.channel = value
            default:
                break
            }
            text = ""
        }
    }

    // MARK: - Installing

    /// Downloads, verifies and installs `update` over `app`.
    ///
    /// - Parameter destination: Where to put the new bundle. Defaults to replacing `app` in place;
    ///   tests pass a scratch location so nothing real is touched.
    public static func install(
        _ update: SparkleUpdate, over app: InstalledApp, destination: URL? = nil,
        log: @escaping @Sendable (String) -> Void
    ) async throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("TrueMacUpdater-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        // 1. Download.
        log("Downloading \(update.downloadURL.absoluteString)")
        var request = URLRequest(url: update.downloadURL, timeoutInterval: 60)
        request.setValue("TrueMacUpdater Sparkle/2", forHTTPHeaderField: "User-Agent")
        let (downloaded, response) = try await URLSession.shared.download(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw SparkleError("The download failed (HTTP \(http.statusCode)).")
        }
        var fileName = response.suggestedFilename ?? update.downloadURL.lastPathComponent
        if fileName.isEmpty || fileName.contains("/") { fileName = "update" }
        let archive = work.appendingPathComponent(fileName)
        try fm.moveItem(at: downloaded, to: archive)

        // 2. Verify the developer's signature over the download.
        let signatureVerified = try verifyEdSignature(archive: archive, update: update, publicKey: app.sparklePublicKey)
        if signatureVerified { log("Developer signature verified.") }
        guard signatureVerified || update.downloadURL.scheme == "https" else {
            throw SparkleError("The download is neither signed nor served over HTTPS, so it can't be trusted.")
        }

        // 3. Unpack and find the new bundle.
        let unpacked = work.appendingPathComponent("unpacked")
        try fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
        let mount = try await unpack(archive, into: unpacked, log: log)
        defer {
            if let mount {
                let detach = Process()
                detach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                detach.arguments = ["detach", mount.path, "-force", "-quiet"]
                try? detach.run()
                detach.waitUntilExit()
            }
        }
        guard let newBundle = findBundle(in: mount ?? unpacked, matching: app) else {
            throw SparkleError("The download did not contain \(app.fileName).")
        }
        guard let newApp = InstalledApp.read(at: newBundle.path) else {
            throw SparkleError("The downloaded app could not be read.")
        }

        // 4. Verify it is really the same app, from the same developer, and really newer.
        guard newApp.bundleID == app.bundleID else {
            throw SparkleError("The download is a different app (\(newApp.bundleID ?? "unknown")).")
        }
        let valid = await Shell.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", newBundle.path])
        guard valid.ok else {
            throw SparkleError("The downloaded app's code signature is not valid.")
        }
        let installedTeam = await teamIdentifier(of: app.path)
        let newTeam = await teamIdentifier(of: newBundle.path)
        if let installedTeam {
            guard newTeam == installedTeam else {
                throw SparkleError("The downloaded app is signed by a different developer than the installed one.")
            }
            log("Code signature verified (team \(installedTeam)).")
        } else if !signatureVerified {
            throw SparkleError("Neither the installed app nor the download carries a signature TrueMacUpdater can verify.")
        }
        if let newBuild = newApp.build, let oldBuild = app.build, Version(newBuild) < Version(oldBuild) {
            throw SparkleError("The download (\(newApp.version ?? newBuild)) is older than the installed app.")
        }

        // 5. Swap it in atomically.
        let target = destination ?? URL(fileURLWithPath: app.path)
        log("Installing to \(target.path)")
        let staging: URL
        do {
            staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true)
        } catch {
            throw SparkleError("TrueMacUpdater doesn't have permission to replace \(app.fileName). Open the app and update it from its own menu.")
        }
        defer { try? fm.removeItem(at: staging) }
        let staged = staging.appendingPathComponent(target.lastPathComponent)
        let copy = await Shell.run("/usr/bin/ditto", [newBundle.path, staged.path])
        guard copy.ok else { throw SparkleError("Copying the new app failed: \(copy.failureSummary)") }

        do {
            if fm.fileExists(atPath: target.path) {
                _ = try fm.replaceItemAt(target, withItemAt: staged)
            } else {
                try fm.moveItem(at: staged, to: target)
            }
        } catch {
            throw SparkleError("TrueMacUpdater doesn't have permission to replace \(app.fileName). Open the app and update it from its own menu.")
        }
    }

    /// Checks the EdDSA (ed25519) signature Sparkle feeds carry. Returns false when the app has no
    /// public key to check against; throws when a key exists and the signature is missing or wrong.
    static func verifyEdSignature(archive: URL, update: SparkleUpdate, publicKey: String?) throws -> Bool {
        guard let publicKey, let keyData = Data(base64Encoded: publicKey),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData) else { return false }
        guard let signatureText = update.edSignature, let signature = Data(base64Encoded: signatureText) else {
            throw SparkleError("The app requires signed updates, but this download has no signature.")
        }
        let data = try Data(contentsOf: archive, options: .mappedIfSafe)
        guard key.isValidSignature(signature, for: data) else {
            throw SparkleError("The download's signature does not match the app's developer key.")
        }
        return true
    }

    /// Unpacks a zip, tar archive or disk image. Returns the mount point for disk images.
    private static func unpack(
        _ archive: URL, into directory: URL, log: @escaping @Sendable (String) -> Void
    ) async throws -> URL? {
        let name = archive.lastPathComponent.lowercased()
        let kind = await Shell.run("/usr/bin/file", ["-b", archive.path]).stdout.lowercased()

        if name.hasSuffix(".dmg") || kind.contains("zlib compressed data") || kind.contains("apple disk image") {
            let mount = directory.appendingPathComponent("volume")
            try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
            log("Opening disk image")
            let result = await Shell.run("/usr/bin/hdiutil", [
                "attach", archive.path, "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount.path,
            ], timeout: 300)
            guard result.ok else { throw SparkleError("The disk image could not be opened: \(result.failureSummary)") }
            return mount
        }
        if name.hasSuffix(".zip") || kind.hasPrefix("zip archive") {
            log("Unpacking archive")
            let result = await Shell.run("/usr/bin/ditto", ["-x", "-k", archive.path, directory.path], timeout: 600)
            guard result.ok else { throw SparkleError("The archive could not be unpacked: \(result.failureSummary)") }
            return nil
        }
        if name.contains(".tar") || name.hasSuffix(".tgz") || name.hasSuffix(".tbz") || kind.contains("tar archive")
            || kind.contains("gzip compressed") || kind.contains("xz compressed") || kind.contains("bzip2 compressed") {
            log("Unpacking archive")
            let result = await Shell.run("/usr/bin/tar", ["-xf", archive.path, "-C", directory.path], timeout: 600)
            guard result.ok else { throw SparkleError("The archive could not be unpacked: \(result.failureSummary)") }
            return nil
        }
        throw SparkleError("This update comes as an installer TrueMacUpdater can't run unattended. Open the app and update it from its own menu.")
    }

    private static func findBundle(in root: URL, matching app: InstalledApp) -> URL? {
        let fm = FileManager.default
        var queue = [(root, 0)]
        var fallback: URL?
        while !queue.isEmpty {
            let (directory, depth) = queue.removeFirst()
            let entries = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isSymbolicLinkKey])) ?? []
            for entry in entries {
                let isLink = (try? entry.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink ?? false
                if isLink { continue }   // e.g. the "Applications" shortcut on a disk image
                if entry.pathExtension == "app" {
                    guard let candidate = InstalledApp.read(at: entry.path) else { continue }
                    if candidate.bundleID == app.bundleID { return entry }
                    if entry.lastPathComponent == app.fileName { fallback = entry }
                } else if depth < 2, entry.hasDirectoryPath {
                    queue.append((entry, depth + 1))
                }
            }
        }
        return fallback
    }

    /// The Apple Developer team that signed a bundle, or nil if it is unsigned or ad-hoc signed.
    static func teamIdentifier(of path: String) async -> String? {
        let result = await Shell.run("/usr/bin/codesign", ["-dv", "--verbose=2", path])
        for line in (result.stderr + "\n" + result.stdout).split(whereSeparator: \.isNewline) {
            guard line.hasPrefix("TeamIdentifier=") else { continue }
            let team = line.dropFirst("TeamIdentifier=".count).trimmingCharacters(in: .whitespaces)
            return team.isEmpty || team == "not set" ? nil : team
        }
        return nil
    }
}
