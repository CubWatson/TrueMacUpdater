import CryptoKit
import Foundation

/// Finds out whether a newer TrueMacUpdater has been released, and installs it when asked.
///
/// The app is not signed by an Apple Developer ID, so Apple's code signature cannot vouch for an
/// update. Instead every release archive is signed with an EdDSA key whose private half never
/// leaves the maintainer's Mac (see Scripts/release-signing.swift). The public half is compiled in
/// below, and an update is installed only if its signature verifies against it.
public enum SelfUpdate {
    /// The public half of the release signing key. Not a secret.
    public static let publicKey = "bsEqBpmdKHnsT+Ug9//C0X2kvAcajchOpYt36wafFmk="

    /// A published release of TrueMacUpdater.
    public struct Release: Hashable, Sendable {
        public var version: String
        public var page: URL
        /// The release's archive of the app and its detached signature, when the release has both.
        public var archive: URL?
        public var signature: URL?

        /// True when this release carries everything needed to install it from inside the app.
        public var canInstall: Bool { archive != nil && signature != nil }
    }

    public struct UpdateError: LocalizedError {
        public var message: String
        public var errorDescription: String? { message }
        init(_ message: String) { self.message = message }
    }

    /// The GitHub repository releases are published to, as "owner/name".
    /// `TMU_RELEASES_REPO` overrides it, for forks.
    public static var repository: String {
        ProcessInfo.processInfo.environment["TMU_RELEASES_REPO"] ?? "CubWatson/TrueMacUpdater"
    }

    /// The version this copy considers itself to be. `TMU_PRETEND_VERSION` overrides it, which is
    /// how the "update available" notice is exercised without publishing a release.
    public static var currentVersion: String {
        ProcessInfo.processInfo.environment["TMU_PRETEND_VERSION"] ?? Engine.version
    }

    /// The page for one specific version's release.
    public static func releasePage(for version: String) -> URL {
        URL(string: "https://github.com/\(repository)/releases/tag/v\(version)")!
    }

    /// The page that always shows the newest release.
    public static var latestReleasePage: URL {
        URL(string: "https://github.com/\(repository)/releases/latest")!
    }

    /// Returns the latest release if it is newer than this copy, otherwise nil. Also nil when the
    /// answer can't be found out (offline, repository unreachable): not knowing is not an error
    /// worth showing anyone.
    public static func newerRelease() async -> Release? {
        guard let latest = await latestRelease() else { return nil }
        return Version(latest.version) > Version(currentVersion) ? latest : nil
    }

    /// The latest published release, from GitHub.
    ///
    /// A public repository answers anonymously. A private one answers 404 to anonymous requests, so
    /// when the GitHub command-line tool is installed and signed in, it is asked instead; that makes
    /// the check work for the owner of a private repository without TrueMacUpdater handling a token.
    public static func latestRelease() async -> Release? {
        let path = "repos/\(repository)/releases/latest"

        var request = URLRequest(url: URL(string: "https://api.github.com/\(path)")!, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("TrueMacUpdater", forHTTPHeaderField: "User-Agent")
        if let (data, response) = try? await URLSession.shared.data(for: request),
           (response as? HTTPURLResponse)?.statusCode == 200,
           let release = parse(data) {
            return release
        }

        if let gh = Shell.locate("gh") {
            let result = await Shell.run(gh, ["api", path], timeout: 20)
            if result.ok, let release = parse(Data(result.stdout.utf8)) { return release }
        }
        return nil
    }

    /// Reads GitHub's "release" JSON. Drafts and pre-releases are ignored.
    static func parse(_ data: Data) -> Release? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = object["tag_name"] as? String,
              object["draft"] as? Bool != true,
              object["prerelease"] as? Bool != true else { return nil }

        var version = tag
        if version.lowercased().hasPrefix("v") { version.removeFirst() }
        guard Version(version).isComparable else { return nil }

        // Only ever use GitHub addresses, whatever the response claims.
        func trusted(_ string: String?) -> URL? {
            guard let url = string.flatMap(URL.init(string:)), url.scheme == "https", url.host == "github.com" else {
                return nil
            }
            return url
        }

        var release = Release(version: version, page: trusted(object["html_url"] as? String) ?? releasePage(for: version))
        for asset in object["assets"] as? [[String: Any]] ?? [] {
            guard let name = asset["name"] as? String,
                  let url = trusted(asset["browser_download_url"] as? String) else { continue }
            // Exact names only, so an unrelated attachment can never be mistaken for the app.
            if name == archiveName(for: version) { release.archive = url }
            if name == archiveName(for: version) + ".sig" { release.signature = url }
        }
        return release
    }

    /// The name of the release asset that holds the app for `version`. The Homebrew cask and
    /// `install.sh` build the same name, so it is part of the release format.
    public static func archiveName(for version: String) -> String {
        "TrueMacUpdater-\(version).zip"
    }

    // MARK: - Installing

    /// The app bundle this code is running from: the app itself, or, for the command-line tool,
    /// the app whose Resources folder it lives in. Nil for a development build run from `.build`.
    public static var installedAppURL: URL? {
        var url = Bundle.main.bundleURL
        if url.pathExtension != "app" {
            // The command-line tool: .../TrueMacUpdater.app/Contents/Resources/tmu, usually reached
            // through a symlink on the PATH. The executable's real location is what matters;
            // argv[0] is just whatever was typed ("tmu") and says nothing about where it lives.
            guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
            url = executable
            for _ in 0..<3 { url.deleteLastPathComponent() }
        }
        guard url.pathExtension == "app", InstalledApp.read(at: url.path)?.bundleID == Engine.bundleID else {
            return nil
        }
        return url
    }

    /// Downloads `release`, verifies it, and replaces the app at `appURL` with it. The caller is
    /// responsible for relaunching afterwards.
    public static func install(
        _ release: Release, replacing appURL: URL, log: @escaping @Sendable (String) -> Void
    ) async throws {
        guard let archiveURL = release.archive, let signatureURL = release.signature else {
            throw UpdateError("This release can’t be installed automatically. Reinstall TrueMacUpdater with Homebrew instead.")
        }
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("TMU-selfupdate-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        func download(_ url: URL, to name: String) async throws -> URL {
            var request = URLRequest(url: url, timeoutInterval: 60)
            request.setValue("TrueMacUpdater", forHTTPHeaderField: "User-Agent")
            let (file, response) = try await URLSession.shared.download(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw UpdateError("The download failed. Check your connection and try again.")
            }
            let destination = work.appendingPathComponent(name)
            try fm.moveItem(at: file, to: destination)
            return destination
        }

        log("Downloading TrueMacUpdater \(release.version)…")
        let archive = try await download(archiveURL, to: "update.zip")
        let signatureFile = try await download(signatureURL, to: "update.zip.sig")
        let signature = (try? String(contentsOf: signatureFile, encoding: .utf8)) ?? ""

        try await installArchive(
            at: archive, signature: signature, expectedVersion: release.version, replacing: appURL, log: log)
    }

    /// Verifies a downloaded archive and installs the app inside it over `appURL`.
    ///
    /// Nothing is replaced unless every check passes:
    /// 1. the archive's signature verifies against `publicKey`;
    /// 2. the app inside is TrueMacUpdater (same bundle identifier);
    /// 3. it is the version the release claims, and newer than `currentVersion`, so an old signed
    ///    archive cannot be passed off as an update;
    /// 4. its code signature is intact.
    static func installArchive(
        at archive: URL, signature: String, expectedVersion: String, replacing appURL: URL,
        publicKey: String = SelfUpdate.publicKey, currentVersion: String = SelfUpdate.currentVersion,
        log: @escaping @Sendable (String) -> Void
    ) async throws {
        let fm = FileManager.default

        // The signature is checked before the archive is unpacked, so nothing from an archive
        // that fails it ever touches the disk.
        guard let keyData = Data(base64Encoded: publicKey),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
              let signatureData = Data(base64Encoded: signature.trimmingCharacters(in: .whitespacesAndNewlines)),
              let archiveData = try? Data(contentsOf: archive, options: .mappedIfSafe),
              key.isValidSignature(signatureData, for: archiveData) else {
            throw UpdateError("The update’s signature doesn’t match, so it was not installed.")
        }
        log("Signature verified.")

        let unpacked = fm.temporaryDirectory.appendingPathComponent("TMU-unpacked-\(UUID().uuidString)")
        try fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: unpacked) }
        let unzip = await Shell.run("/usr/bin/ditto", ["-x", "-k", archive.path, unpacked.path], timeout: 120)
        guard unzip.ok else { throw UpdateError("The update couldn’t be unpacked: \(unzip.failureSummary)") }

        let newURL = unpacked.appendingPathComponent(appURL.lastPathComponent)
        guard let newApp = InstalledApp.read(at: newURL.path), newApp.bundleID == Engine.bundleID else {
            throw UpdateError("The update doesn’t contain TrueMacUpdater.")
        }
        guard let newVersion = newApp.version, Version(newVersion) == Version(expectedVersion) else {
            throw UpdateError("The update isn’t the version it claims to be.")
        }
        guard Version(newVersion) > Version(currentVersion) else {
            throw UpdateError("The update (\(newVersion)) isn’t newer than this copy (\(currentVersion)).")
        }
        let intact = await Shell.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", newURL.path])
        guard intact.ok else { throw UpdateError("The update is damaged (its code signature is not intact).") }

        log("Installing TrueMacUpdater \(newVersion)…")
        let permission = UpdateError(
            "TrueMacUpdater doesn’t have permission to replace itself at \(appURL.path). Reinstall it with Homebrew instead.")
        guard let staging = try? fm.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: appURL, create: true) else {
            throw permission
        }
        defer { try? fm.removeItem(at: staging) }
        let staged = staging.appendingPathComponent(appURL.lastPathComponent)
        let copy = await Shell.run("/usr/bin/ditto", [newURL.path, staged.path], timeout: 120)
        guard copy.ok else { throw UpdateError("Copying the update failed: \(copy.failureSummary)") }
        do {
            _ = try fm.replaceItemAt(appURL, withItemAt: staged)
        } catch {
            throw permission
        }
        log("Installed.")
    }

    /// Starts a tiny background process that waits for this one to exit and then opens `appURL`.
    /// Call it immediately before quitting.
    public static func relaunchAfterExit(_ appURL: URL) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        // The new copy must not inherit this copy's testing override, or it would believe it is
        // still the old version.
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "TMU_PRETEND_VERSION")
        process.environment = environment
        // The path is passed as an argument ($0), never spliced into the script text.
        process.arguments = [
            "-c", "while /bin/kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open \"$0\"",
            appURL.path,
        ]
        try? process.run()
    }
}
