import Foundation

/// The newest version of Mac App Store apps, from Apple's public lookup service.
///
/// This needs no account and no extra tool. It is what TrueMacUpdater uses when `mas` is not
/// installed. Its answers can trail the App Store by a few days while an update rolls out, so
/// `mas` remains the better source when it is there.
public enum AppStoreLookup {
    public struct Entry: Hashable, Sendable {
        public var bundleID: String
        public var version: String
        /// The App Store's numeric id for the app.
        public var appID: String
        public var minimumSystem: String?
    }

    public struct LookupError: LocalizedError {
        public var message: String
        public var errorDescription: String? { message }
    }

    static let endpoint = "https://itunes.apple.com/lookup"

    /// Parses a lookup response into one entry per bundle identifier.
    ///
    /// Apple lists a Mac-only app as `mac-software` and an app sold for Mac, iPhone and iPad
    /// together as plain `software`. Both are kept (the caller only asks about apps that are
    /// installed on this Mac from the App Store); when both exist for one identifier, the Mac
    /// one wins. A combined listing's minimum system is the iPhone's, so it is not used.
    static func parse(_ data: Data) -> [Entry] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = root["results"] as? [[String: Any]] else { return [] }
        var macOnly: [String: Entry] = [:]
        var combined: [String: Entry] = [:]
        var order: [String] = []
        for result in results {
            guard let kind = result["kind"] as? String, kind == "mac-software" || kind == "software",
                  let bundleID = result["bundleId"] as? String,
                  let version = result["version"] as? String else { continue }
            let appID: String
            if let number = result["trackId"] as? NSNumber { appID = number.stringValue }
            else if let text = result["trackId"] as? String { appID = text }
            else { continue }
            let key = bundleID.lowercased()
            if !order.contains(key) { order.append(key) }
            if kind == "mac-software" {
                macOnly[key] = macOnly[key] ?? Entry(bundleID: bundleID, version: version, appID: appID,
                                                     minimumSystem: result["minimumOsVersion"] as? String)
            } else {
                combined[key] = combined[key] ?? Entry(bundleID: bundleID, version: version, appID: appID, minimumSystem: nil)
            }
        }
        return order.compactMap { macOnly[$0] ?? combined[$0] }
    }

    /// The storefront to ask: the Mac's region, which is the best public hint of the App Store
    /// account's country.
    public static var storefront: String {
        (Locale.current.region?.identifier ?? "US").lowercased()
    }

    /// Looks up `bundleIDs`. Apps the first storefront doesn't list are asked for again in the US
    /// one, since an app is the same download wherever it is sold.
    public static func lookup(bundleIDs: [String], country: String = storefront) async throws -> [Entry] {
        var entries = try await fetch(bundleIDs, country: country)
        let found = Set(entries.map { $0.bundleID.lowercased() })
        let missing = bundleIDs.filter { !found.contains($0.lowercased()) }
        if !missing.isEmpty, country != "us" {
            entries += (try? await fetch(missing, country: "us")) ?? []
        }
        return entries
    }

    private static func fetch(_ bundleIDs: [String], country: String) async throws -> [Entry] {
        var entries: [Entry] = []
        // Apple accepts several ids per request; keep each address a sensible length.
        for start in stride(from: 0, to: bundleIDs.count, by: 25) {
            let batch = bundleIDs[start..<min(start + 25, bundleIDs.count)]
            var components = URLComponents(string: endpoint)!
            components.queryItems = [
                URLQueryItem(name: "bundleId", value: batch.joined(separator: ",")),
                URLQueryItem(name: "country", value: country),
            ]
            guard let url = components.url else { continue }
            var request = URLRequest(url: url, timeoutInterval: 20)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw LookupError(message: "Apple's app catalog could not be reached.")
            }
            entries += parse(data)
        }
        return entries
    }

    /// The App Store page of one app, opened in the App Store app.
    public static func storePage(appID: String) -> URL {
        URL(string: "macappstore://apps.apple.com/app/id\(appID)")!
    }
}
