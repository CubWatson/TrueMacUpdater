import Foundation

/// Mac App Store updates, through the `mas` command-line tool.
public struct AppStore: Sendable {
    public let mas: String

    public static func locate() -> AppStore? {
        Shell.locate("mas").map(AppStore.init(mas:))
    }

    public init(mas: String) { self.mas = mas }

    public struct Pending: Hashable, Sendable {
        public var appID: String
        public var name: String
        public var installed: String?
        public var available: String?
        public var bundleID: String?
        public var path: String?
    }

    public struct StoreError: LocalizedError {
        public var message: String
        public var errorDescription: String? { message }
    }

    /// Lists pending updates.
    ///
    /// Uses mas's `--accurate` mode, which asks the App Store itself. The default mode compares
    /// against the public catalog and misses updates that are still rolling out. If the accurate
    /// check fails (for example when signed out), the catalog comparison is used instead.
    public func outdated() async throws -> [Pending] {
        let accurate = await Shell.run(mas, ["outdated", "--accurate", "--json"], timeout: 300)
        if accurate.ok { return Self.parseOutdated(accurate.stdout) }
        let fallback = await Shell.run(mas, ["outdated", "--json"], timeout: 180)
        guard fallback.ok else { throw StoreError(message: fallback.failureSummary) }
        return Self.parseOutdated(fallback.stdout)
    }

    /// `mas outdated --json` prints one JSON object per app (or an array, in some versions).
    static func parseOutdated(_ output: String) -> [Pending] {
        var objects: [[String: Any]] = []
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if let whole = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) {
            if let array = whole as? [[String: Any]] { objects = array }
            if let single = whole as? [String: Any] { objects = [single] }
        } else {
            for line in trimmed.split(whereSeparator: \.isNewline) {
                if let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] {
                    objects.append(object)
                }
            }
        }

        return objects.compactMap { object in
            let id: String
            if let number = object["adamID"] as? NSNumber { id = number.stringValue }
            else if let string = object["adamID"] as? String { id = string }
            else { return nil }

            var path = object["path"] as? String
            // mas reports the firmlinked data-volume path; normalise it to the path people see.
            let dataVolume = "/System/Volumes/Data"
            if let full = path, full.hasPrefix(dataVolume + "/") { path = String(full.dropFirst(dataVolume.count)) }

            return Pending(
                appID: id,
                name: object["name"] as? String ?? "App \(id)",
                installed: object["version"] as? String,
                available: object["newVersion"] as? String,
                bundleID: object["bundleID"] as? String,
                path: path
            )
        }
    }

    /// Installs the update for one App Store app. `mas` requires root to update apps.
    ///
    /// Two things here were learned the hard way:
    /// - `--force`, not `--accurate`. Accurate mode decides whether an app is outdated by starting
    ///   a download and cancelling it, and that cancellation then lands on the real download
    ///   ("Download cancelled for …"). The check has already been done by `outdated()`, so the
    ///   install skips it and downloads directly.
    /// - One app per run. When one download fails, `mas` abandons the rest of its list, and the
    ///   error it prints cannot be attributed to a particular app.
    public func update(
        appID: String, askpass: [String: String], onLine: @escaping @Sendable (String) -> Void
    ) async -> ShellResult {
        let arguments = ["-A", "--", mas, "update", "--force", appID]
        let first = await Shell.run("/usr/bin/sudo", arguments, environment: askpass, onLine: onLine)
        guard !first.ok, Self.wasCancelledDownload(first) else { return first }

        // The App Store sometimes still has an earlier cancelled download in flight. Give it a
        // moment to settle and try once more.
        onLine("The App Store cancelled the download. Trying once more…")
        try? await Task.sleep(nanoseconds: 8_000_000_000)
        return await Shell.run("/usr/bin/sudo", arguments, environment: askpass, onLine: onLine)
    }

    static func wasCancelledDownload(_ result: ShellResult) -> Bool {
        (result.stdout + result.stderr).lowercased().contains("download cancelled")
    }

    /// The App Store's own Updates page, for when `mas` cannot install something.
    public static let updatesPageURL = URL(string: "macappstore://showUpdatesPage")!
}
