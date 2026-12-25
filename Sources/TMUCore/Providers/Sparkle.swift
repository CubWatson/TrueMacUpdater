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
        var maximumSystemVersion: String?
        /// "arm64" when the update needs Apple silicon.
        var hardwareRequirements: String?
        /// Copies with a lower build than this must be asked before they get the update.
        var minimumAutoupdateVersion: String?
        var channel: String?
        var os: String?
    }

    /// Returns the newest update the app's feed offers for this Mac, or nil if the app is current.
    public static func check(_ app: InstalledApp) async throws -> SparkleUpdate? {
        guard let feed = app.sparkleFeed else { return nil }
        // A feed read over plain HTTP can be rewritten on the way. That is only tolerable when
        // the app signs its updates, because then a rewritten feed can't produce an installable one.
        guard feed.isSecureWeb || edKey(app.sparklePublicKey) != nil else {
            throw SparkleError("The update feed isn't served securely and the app doesn't sign its updates.")
        }
        var request = URLRequest(url: feed, timeoutInterval: 20)
        request.setValue("TrueMacUpdater Sparkle/2", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw SparkleError("The update feed returned HTTP \(http.statusCode).")
        }
        return try newestUpdate(inFeed: data, for: app, feedURL: feed)
    }

    /// The newest update in a downloaded feed, or nil when the app is current.
    ///
    /// A parked domain or a moved feed answers 200 with something that isn't a feed. That is
    /// "couldn't be read", not "nothing newer", so a feed with no entries at all is an error.
    static func newestUpdate(inFeed data: Data, for app: InstalledApp, feedURL: URL) throws -> SparkleUpdate? {
        let items = parseFeed(data)
        guard !items.isEmpty else {
            throw SparkleError("The update feed has no entries TrueMacUpdater can read.")
        }
        return newestUpdate(in: items, for: app, feedURL: feedURL)
    }

    static func newestUpdate(
        in items: [FeedItem], for app: InstalledApp, feedURL: URL,
        systemVersion: String = currentSystemVersion(), isArm: Bool = AppResolver.isArm
    ) -> SparkleUpdate? {
        let system = Version(systemVersion)
        let eligible = items.filter { item in
            guard item.url != nil, item.channel == nil else { return false }   // default channel only
            if let os = item.os, os.lowercased() != "macos" { return false }
            if let minimum = item.minimumSystemVersion, Version(minimum) > system { return false }
            if let maximum = item.maximumSystemVersion, Version(maximum) < system { return false }
            if let hardware = item.hardwareRequirements, hardware.lowercased().contains("arm64"), !isArm { return false }
            return item.build != nil || item.shortVersion != nil
        }

        func sortKey(_ item: FeedItem) -> Version { Version(item.build ?? item.shortVersion ?? "0") }
        // Sparkle's own rule: compare the feed's build number with the app's CFBundleVersion.
        func isNewer(_ item: FeedItem) -> Bool {
            if let feedBuild = item.build, let installedBuild = app.build {
                return Version(feedBuild) > Version(installedBuild)
            }
            if let feedShort = item.shortVersion, let installedShort = app.version {
                return Version(feedShort) > Version(installedShort)
            }
            return false
        }
        func isMajor(_ item: FeedItem) -> Bool {
            guard let minimum = item.minimumAutoupdateVersion, let installed = app.build ?? app.version else { return false }
            return Version(installed) < Version(minimum)
        }
        // Also Sparkle's: the newest update within the installed major version goes first, and a
        // major upgrade is only offered when there is no such update left.
        let newer = eligible.filter(isNewer)
        let minor = newer.filter { !isMajor($0) }
        guard let best = (minor.isEmpty ? newer : minor).max(by: { sortKey($0) < sortKey($1) }),
              let urlString = best.url,
              let url = URL(string: urlString, relativeTo: feedURL)?.absoluteURL else { return nil }

        return SparkleUpdate(
            downloadURL: url,
            build: best.build ?? best.shortVersion ?? "",
            shortVersion: best.shortVersion ?? best.build ?? "",
            edSignature: best.edSignature,
            expectedLength: best.length,
            isMajorUpgrade: isMajor(best),
            isMajorUpgradeWaiting: !isMajor(best) && minor.count < newer.count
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
            case "sparkle:maximumSystemVersion" where !value.isEmpty:
                current?.maximumSystemVersion = value
            case "sparkle:hardwareRequirements" where !value.isEmpty:
                current?.hardwareRequirements = value
            case "sparkle:minimumAutoupdateVersion" where !value.isEmpty:
                current?.minimumAutoupdateVersion = value
            case "sparkle:channel" where !value.isEmpty:
                current?.channel = value
            default:
                break
            }
            text = ""
        }
    }

    // MARK: - Installing

    /// Downloads, verifies and installs `update` over `app`, through the shared `Installer`.
    ///
    /// - Parameter destination: Where to put the new bundle. Defaults to replacing `app` in place;
    ///   tests pass a scratch location so nothing real is touched.
    public static func install(
        _ update: SparkleUpdate, over app: InstalledApp, destination: URL? = nil,
        log: @escaping @Sendable (String) -> Void
    ) async throws {
        try await Installer.install(Installer.Request(update), over: app, destination: destination, log: log)
    }

    /// Checks the EdDSA (ed25519) signature Sparkle feeds carry. Returns false when the app has no
    /// public key to check against; throws when a key exists and the signature is missing or wrong.
    /// The app's EdDSA public key, when `SUPublicEDKey` holds a usable one.
    static func edKey(_ text: String?) -> Curve25519.Signing.PublicKey? {
        guard let text, let data = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return try? Curve25519.Signing.PublicKey(rawRepresentation: data)
    }

    static func verifyEdSignature(archive: URL, update: SparkleUpdate, publicKey: String?) throws -> Bool {
        try verifyEdSignature(archive: archive, signature: update.edSignature, publicKey: publicKey)
    }

    static func verifyEdSignature(archive: URL, signature signatureText: String?, publicKey: String?) throws -> Bool {
        // No key: the app doesn't sign its updates. A key that can't be read is different: the
        // app does ask for signed updates, so nothing can be accepted without one.
        guard let publicKey else { return false }
        guard let key = edKey(publicKey) else {
            throw SparkleError("The app's update key can't be read, so its updates can't be verified.")
        }
        guard let signatureText, let signature = Data(base64Encoded: signatureText) else {
            throw SparkleError("The app requires signed updates, but this download has no signature.")
        }
        let data = try Data(contentsOf: archive, options: .mappedIfSafe)
        guard key.isValidSignature(signature, for: data) else {
            throw SparkleError("The download's signature does not match the app's developer key.")
        }
        return true
    }
}
