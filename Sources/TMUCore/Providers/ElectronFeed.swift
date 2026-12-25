import Foundation

/// Updates for Electron apps built with electron-builder.
///
/// Such an app carries `Contents/Resources/app-update.yml`, which names where its updater looks.
/// That place serves `latest-mac.yml`: the newest version, the files to download and a SHA-512 for
/// each. TrueMacUpdater reads the same two files the app's own updater would, and installs the
/// same download through `Installer`.
public enum ElectronFeed {
    public struct FeedError: LocalizedError {
        public var message: String
        /// The app names a kind of feed TrueMacUpdater can't read (a private or unknown provider),
        /// as opposed to a feed that should work but didn't answer.
        public var unsupported: Bool
        public var errorDescription: String? { message }
    }

    // MARK: - app-update.yml

    /// The address of the app's `latest-mac.yml`, worked out from `app-update.yml` by the same
    /// rules electron-updater uses. Returns nil for providers that need credentials or that
    /// TrueMacUpdater doesn't know.
    static func manifestURL(fromConfiguration text: String) -> URL? {
        let values = topLevelValues(text)
        guard let provider = values["provider"]?.lowercased() else { return nil }
        let channel = (values["channel"] ?? "latest") + "-mac.yml"

        func join(_ base: String, _ path: String?) -> String {
            var url = base.hasSuffix("/") ? String(base.dropLast()) : base
            if let path, !path.isEmpty { url += path.hasPrefix("/") ? path : "/" + path }
            return url
        }

        let base: String
        switch provider {
        case "generic":
            guard let url = values["url"] else { return nil }
            base = join(url, nil)
        case "s3":
            guard let bucket = values["bucket"] else { return nil }
            let region = values["region"]
            if values["accelerate"] == "true" {
                base = join("https://\(bucket).s3-accelerate.amazonaws.com", values["path"])
            } else if let endpoint = values["endpoint"] {
                base = join("\(join(endpoint, nil))/\(bucket)", values["path"])
            } else if bucket.contains(".") {
                guard let region else { return nil }
                base = join(region == "us-east-1"
                    ? "https://s3.amazonaws.com/\(bucket)"
                    : "https://s3-\(region).amazonaws.com/\(bucket)", values["path"])
            } else if region == "cn-north-1" {
                base = join("https://\(bucket).s3.cn-north-1.amazonaws.com.cn", values["path"])
            } else {
                base = join("https://\(bucket).s3.amazonaws.com", values["path"])
            }
        case "spaces":
            guard let name = values["name"], let region = values["region"] else { return nil }
            base = join("https://\(name).\(region).digitaloceanspaces.com", values["path"])
        case "r2":
            // Without a public address the bucket needs credentials.
            guard let publicURL = values["publicUrl"] else { return nil }
            base = join(publicURL, values["path"])
        case "github":
            guard values["private"] != "true", let owner = values["owner"], let repo = values["repo"] else { return nil }
            let host = values["host"] ?? "github.com"
            // GitHub forwards this to the newest full release's copy of the file.
            base = "\(values["protocol"] ?? "https")://\(host)/\(owner)/\(repo)/releases/latest/download"
        default:
            return nil
        }
        guard let url = URL(string: "\(base)/\(channel)"), url.scheme?.lowercased() == "https" else { return nil }
        return url
    }

    /// `key: value` pairs at the start of a line. Enough for the flat files electron-builder writes.
    static func topLevelValues(_ text: String) -> [String: String] {
        var values: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let first = line.first, !first.isWhitespace, first != "#", first != "-" else { continue }
            guard let (key, value) = keyValue(line) else { continue }
            if !value.isEmpty { values[key] = value }
        }
        return values
    }

    private static func keyValue(_ line: Substring) -> (String, String)? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let key = line[..<colon].trimmingCharacters(in: .whitespaces)
        var value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        if value.count >= 2, let quote = value.first, quote == "'" || quote == "\"", value.last == quote {
            value = String(value.dropFirst().dropLast())
        }
        return key.isEmpty ? nil : (key, value)
    }

    // MARK: - latest-mac.yml

    struct Manifest: Hashable {
        struct File: Hashable {
            var url: String
            var sha512: String?
        }
        var version: String
        var files: [File]
        /// The oldest system the update runs on, as a **Darwin kernel** version ("24.0.0" is
        /// macOS 15), because that is what electron-updater compares it with.
        var minimumSystemVersion: String?
    }

    static func parseManifest(_ text: String) -> Manifest? {
        var version: String?
        var minimum: String?
        var files: [Manifest.File] = []
        var legacyPath: String?
        var legacySHA: String?
        var inFiles = false

        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let indented = line.first?.isWhitespace == true || trimmed.hasPrefix("-")

            if !indented {
                inFiles = false
                guard let (key, value) = keyValue(Substring(trimmed)) else { continue }
                switch key {
                case "version": version = value
                case "files": inFiles = true
                case "path": legacyPath = value
                case "sha512": legacySHA = value
                case "minimumSystemVersion": minimum = value
                default: break
                }
            } else if inFiles {
                var entry = Substring(trimmed)
                if entry.hasPrefix("-") {
                    files.append(Manifest.File(url: "", sha512: nil))
                    entry = entry.dropFirst()
                }
                guard !files.isEmpty, let (key, value) = keyValue(entry) else { continue }
                if key == "url" { files[files.count - 1].url = value }
                if key == "sha512" { files[files.count - 1].sha512 = value }
            }
        }
        files.removeAll { $0.url.isEmpty }
        // Old manifests list a single file as `path` + `sha512` at the top level.
        if files.isEmpty, let legacyPath, !legacyPath.isEmpty {
            files = [Manifest.File(url: legacyPath, sha512: legacySHA)]
        }
        guard let version, !version.isEmpty, !files.isEmpty else { return nil }
        return Manifest(version: version, files: files, minimumSystemVersion: minimum.flatMap { $0.isEmpty ? nil : $0 })
    }

    /// The file electron-updater itself would pick for this Mac, restricted to kinds TrueMacUpdater
    /// can install: on Apple silicon the arm64 files when there are any, otherwise the others;
    /// a zip before a disk image.
    static func pickFile(_ files: [Manifest.File], isArm: Bool) -> Manifest.File? {
        func isArmFile(_ file: Manifest.File) -> Bool { file.url.lowercased().contains("arm64") }
        let forThisMac = isArm && files.contains(where: isArmFile)
            ? files.filter(isArmFile)
            : files.filter { !isArmFile($0) }
        func kind(_ file: Manifest.File) -> String {
            let path = file.url.split(separator: "?").first.map(String.init) ?? file.url
            return (path as NSString).pathExtension.lowercased()
        }
        return forThisMac.first { kind($0) == "zip" } ?? forThisMac.first { kind($0) == "dmg" }
    }

    /// Resolves a file name from a manifest against the manifest's own address.
    static func resolve(_ file: String, against manifest: URL) -> URL? {
        let resolved: URL?
        if file.contains("://") {
            resolved = URL(string: file) ?? file.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed).flatMap(URL.init(string:))
        } else {
            let encoded = file.contains("%")
                ? file
                : (file.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file)
            resolved = URL(string: encoded, relativeTo: manifest.deletingLastPathComponent())?.absoluteURL
        }
        // Whatever the manifest says, only an ordinary https address is ever used.
        guard let resolved, resolved.isSecureWeb else { return nil }
        return resolved
    }

    // MARK: - Checking

    /// Asks the app's own feed whether a newer version exists for this Mac.
    public static func check(_ app: InstalledApp) async throws -> Finding {
        guard let file = app.electronUpdateFile,
              let configuration = try? String(contentsOfFile: file, encoding: .utf8) else {
            throw FeedError(message: "The app has no update settings file.", unsupported: true)
        }
        guard let manifestURL = manifestURL(fromConfiguration: configuration) else {
            throw FeedError(message: "The app's update feed needs an account or is of a kind TrueMacUpdater can't read.", unsupported: true)
        }
        var request = URLRequest(url: manifestURL, timeoutInterval: 20)
        request.setValue("TrueMacUpdater", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw FeedError(message: "The update feed returned HTTP \(http.statusCode).", unsupported: false)
        }
        guard let manifest = parseManifest(String(decoding: data, as: UTF8.self)) else {
            throw FeedError(message: "The update feed could not be read.", unsupported: false)
        }
        guard (response.url ?? manifestURL).isSecureWeb else {
            throw FeedError(message: "The update feed isn't served securely.", unsupported: false)
        }
        // File names are resolved against the address from `app-update.yml`, as electron-updater
        // does, not against wherever the request was redirected: GitHub serves the manifest from
        // a storage host where the other files don't live under the same path.
        return try finding(in: manifest, for: app, manifestURL: manifestURL)
    }

    /// The kernel's version, what Node calls `os.release()`: "24.6.0" on macOS 15.6.
    static func currentDarwinVersion() -> String {
        var info = utsname()
        guard uname(&info) == 0 else { return "0" }
        return withUnsafeBytes(of: &info.release) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    static func finding(
        in manifest: Manifest, for app: InstalledApp, manifestURL: URL,
        darwinVersion: String = currentDarwinVersion(),
        isArm: Bool = {
            #if arch(arm64)
            return true
            #else
            return false
            #endif
        }()
    ) throws -> Finding {
        guard let installed = app.version, Version(installed).isComparable, Version(manifest.version).isComparable else {
            throw FeedError(message: "The feed's version (\(manifest.version)) can't be compared with the installed one.", unsupported: false)
        }
        guard Version(manifest.version) > Version(installed) else { return .current }
        if let minimum = manifest.minimumSystemVersion, Version(minimum) > Version(darwinVersion) { return .current }
        if let file = pickFile(manifest.files, isArm: isArm), let url = resolve(file.url, against: manifestURL) {
            return .update(Download(url: url, version: manifest.version, sha512: file.sha512, origin: .electron))
        }
        // Newer, but only as something TrueMacUpdater can't install (an installer package, say).
        if let url = manifest.files.lazy.compactMap({ resolve($0.url, against: manifestURL) }).first {
            return .notice(version: manifest.version, page: url)
        }
        // Newer, with nowhere safe to get it from: say so, rather than calling the app current.
        throw FeedError(message: "The feed lists version \(manifest.version) without a usable download address.", unsupported: false)
    }
}
