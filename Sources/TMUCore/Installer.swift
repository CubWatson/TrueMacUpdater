import CryptoKit
import Foundation

/// Downloads a new copy of an app, proves it is the same app from the same developer, and swaps
/// it in. Every source that TrueMacUpdater installs from itself (Sparkle feeds, Homebrew's catalog,
/// electron-updater feeds, Installomator labels, GitHub releases) goes through this one path, so
/// the rules about what may replace an installed app live in exactly one place.
public enum Installer {
    public struct InstallError: LocalizedError {
        public var message: String
        public var errorDescription: String? { message }
        public init(_ message: String) { self.message = message }
    }

    /// One download and everything known about what it must be.
    public struct Request: Sendable {
        public var url: URL
        public var userAgent = "TrueMacUpdater"
        /// The EdDSA signature a Sparkle feed publishes for this file. Checked against the public
        /// key embedded in the installed app when `checksSparkleSignature` is set.
        public var edSignature: String?
        public var checksSparkleSignature = false
        /// Hex SHA-256 the file must have.
        public var sha256: String?
        /// Base64 SHA-512 the file must have.
        public var sha512: String?
        /// A developer team the source names, checked in addition to the installed copy's team.
        public var expectedTeamID: String?
        /// Require macOS's own verdict (signed by an identified developer and notarized) on the
        /// new copy. Set for every source that has no developer signature over the download.
        public var requiresGatekeeper = false
        /// Where the download actually came from, after any redirects.
        public var servedFrom: URL?

        public init(url: URL) { self.url = url }

        public init(_ update: SparkleUpdate) {
            url = update.downloadURL
            userAgent = "TrueMacUpdater Sparkle/2"
            edSignature = update.edSignature
            checksSparkleSignature = true
        }

        public init(_ download: Download) {
            url = download.url
            sha256 = download.sha256
            sha512 = download.sha512
            expectedTeamID = download.expectedTeamID
            requiresGatekeeper = true
        }
    }

    /// Downloads, verifies and installs `request` over `app`.
    ///
    /// - Parameter destination: Where to put the new bundle. Defaults to replacing `app` in place;
    ///   tests pass a scratch location so nothing real is touched.
    public static func install(
        _ request: Request, over app: InstalledApp, destination: URL? = nil,
        log: @escaping @Sendable (String) -> Void
    ) async throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("TrueMacUpdater-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        // 1. Download.
        log("Downloading \(request.url.absoluteString)")
        var urlRequest = URLRequest(url: request.url, timeoutInterval: 60)
        urlRequest.setValue(request.userAgent, forHTTPHeaderField: "User-Agent")
        let (downloaded, response) = try await URLSession.shared.download(for: urlRequest)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw InstallError("The download failed (HTTP \(http.statusCode)).")
        }
        var fileName = response.suggestedFilename ?? request.url.lastPathComponent
        if fileName.isEmpty || fileName.contains("/") { fileName = "update" }
        let archive = work.appendingPathComponent(fileName)
        try fm.moveItem(at: downloaded, to: archive)

        var served = request
        served.servedFrom = response.url
        try await install(archive: archive, served, over: app, destination: destination, work: work, log: log)
    }

    /// Steps 2 to 5 for a file that is already on disk. Separate from the download so the
    /// self-tests can put every check in front of a real archive without a network.
    static func install(
        archive: URL, _ request: Request, over app: InstalledApp, destination: URL?, work: URL,
        log: @escaping @Sendable (String) -> Void
    ) async throws {
        let fm = FileManager.default
        // Without a bundle identifier there is nothing to hold the download to.
        guard let bundleID = app.bundleID, !bundleID.isEmpty else {
            throw InstallError("\(app.name) has no bundle identifier, so TrueMacUpdater can't confirm a download is the same app.")
        }

        // 2. Verify the file itself: the developer's signature, and any checksum the source gave.
        var signatureVerified = false
        if request.checksSparkleSignature {
            signatureVerified = try Sparkle.verifyEdSignature(
                archive: archive, signature: request.edSignature, publicKey: app.sparklePublicKey)
            if signatureVerified { log("Developer signature verified.") }
        }
        if let expected = request.sha256 {
            let actual = try sha256(of: archive)
            guard actual.caseInsensitiveCompare(expected.trimmingCharacters(in: .whitespaces)) == .orderedSame else {
                throw InstallError("The download doesn't match the checksum published for it, so it was not installed.")
            }
            log("Checksum verified (SHA-256).")
        }
        if let expected = request.sha512 {
            let actual = try sha512Base64(of: archive)
            guard actual == expected.trimmingCharacters(in: .whitespaces) else {
                throw InstallError("The download doesn't match the checksum published for it, so it was not installed.")
            }
            log("Checksum verified (SHA-512).")
        }
        // An unsigned download must have travelled over HTTPS all the way, redirects included.
        let secure = request.url.isSecureWeb && (request.servedFrom?.isSecureWeb ?? true)
        guard signatureVerified || secure else {
            throw InstallError("The download is neither signed nor served over HTTPS, so it can't be trusted.")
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
            throw InstallError("The download did not contain \(app.fileName).")
        }
        guard let newApp = InstalledApp.read(at: newBundle.path) else {
            throw InstallError("The downloaded app could not be read.")
        }

        // 4. Verify it is really the same app, from the same developer, and not older.
        guard newApp.bundleID == bundleID else {
            throw InstallError("The download is a different app (\(newApp.bundleID ?? "unknown")).")
        }
        let valid = await Shell.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", newBundle.path], timeout: 600)
        guard valid.ok else {
            throw InstallError("The downloaded app's code signature is not valid.")
        }
        // Who signed it. The team named inside a signature is only text the signer wrote, so it is
        // never compared directly: the download must validate against a certificate Apple issued
        // to the team in question.
        let installedTeam = CodeSignature.read(at: app.path)?.teamID
        if let expected = request.expectedTeamID {
            guard CodeSignature.isSigned(at: newBundle.path, byTeam: expected) else {
                throw InstallError("The download is not signed by the developer its source names.")
            }
        }
        if let installedTeam {
            guard CodeSignature.isSigned(at: newBundle.path, byTeam: installedTeam) else {
                throw InstallError("The downloaded app is signed by a different developer than the installed one.")
            }
            log("Code signature verified (team \(installedTeam)).")
        } else if !signatureVerified {
            throw InstallError(
                "The installed copy of \(app.name) isn't signed by an identified developer, so TrueMacUpdater can't confirm the download comes from the same one.")
        }
        if request.requiresGatekeeper && !signatureVerified {
            guard await Gatekeeper.accepts(newBundle.path) else {
                throw InstallError("macOS did not accept the downloaded app (it is not notarized by Apple), so it was not installed.")
            }
            log("Accepted by Gatekeeper (notarized).")
        }
        if let minimum = newApp.minimumSystem, Version(minimum).isComparable,
           Version(minimum) > Version(Sparkle.currentSystemVersion()) {
            throw InstallError("The new version needs macOS \(minimum) or later, so it was not installed.")
        }
        guard Self.canRun(Self.processors(of: newBundle), insteadOf: Self.processors(of: URL(fileURLWithPath: app.path))) else {
            throw InstallError("The download is for a different kind of Mac processor than the installed app, so it was not installed.")
        }
        // `app` was read before the download. If the copy on disk is another one by now, the checks
        // below would compare the download with an app that is no longer there.
        try requireUnchanged(app)
        // A source can announce a version before its download has changed. Reporting that as an
        // update would be untrue, and it would be on offer again at the next check.
        if Fingerprint(newBundle.path) == Fingerprint(app.path) {
            throw InstallError("The download is still version \(newApp.version ?? "?"), the copy that is already installed. The new version may not be available yet.")
        }
        // The visible version decides; the build number breaks a tie (it is what Sparkle compares).
        var versionOrder: ComparisonResult?
        if let newVersion = newApp.version, let oldVersion = app.version,
           Version(newVersion).isComparable, Version(oldVersion).isComparable {
            let (new, old) = (Version(newVersion), Version(oldVersion))
            versionOrder = new < old ? .orderedAscending : (new == old ? .orderedSame : .orderedDescending)
        }
        var buildIsOlder = false
        if let newBuild = newApp.build, let oldBuild = app.build { buildIsOlder = Version(newBuild) < Version(oldBuild) }
        if versionOrder == .orderedAscending || (versionOrder != .orderedDescending && buildIsOlder) {
            throw InstallError("The download (\(newApp.version ?? newApp.build ?? "unknown version")) is older than the installed app.")
        }

        // 5. Swap it in atomically.
        let target = destination ?? URL(fileURLWithPath: app.path)
        log("Installing to \(target.path)")
        let staging: URL
        do {
            staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true)
        } catch {
            throw InstallError("TrueMacUpdater doesn't have permission to replace \(app.fileName). Open the app and update it from its own menu.")
        }
        defer { try? fm.removeItem(at: staging) }
        let staged = staging.appendingPathComponent(target.lastPathComponent)
        let copy = await Shell.run("/usr/bin/ditto", [newBundle.path, staged.path], timeout: 1800)
        guard copy.ok else { throw InstallError("Copying the new app failed: \(copy.failureSummary)") }

        // The copy about to be installed is checked once more: the unpacked files sat in a
        // folder other programs of this user could write to.
        let stagedValid = await Shell.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", staged.path], timeout: 600)
        guard stagedValid.ok, InstalledApp.read(at: staged.path)?.bundleID == bundleID,
              installedTeam.map({ CodeSignature.isSigned(at: staged.path, byTeam: $0) }) ?? true,
              request.expectedTeamID.map({ CodeSignature.isSigned(at: staged.path, byTeam: $0) }) ?? true else {
            throw InstallError("The copy prepared for installing no longer matches what was verified, so nothing was installed.")
        }

        // Copying takes a while too, so ask again at the last moment.
        try requireUnchanged(app)
        do {
            if fm.fileExists(atPath: target.path) {
                _ = try fm.replaceItemAt(target, withItemAt: staged)
            } else {
                try fm.moveItem(at: staged, to: target)
            }
        } catch {
            throw InstallError("TrueMacUpdater couldn't replace \(app.fileName) (\(error.localizedDescription)). Open the app and update it from its own menu.")
        }
    }

    // MARK: - Comparing copies

    /// Refuses to go on when the installed app is no longer the copy `app` describes.
    ///
    /// Many apps keep an update ready and install it the moment they quit, which is just when
    /// TrueMacUpdater has asked them to. Their copy can be newer than the download, so it stays.
    private static func requireUnchanged(_ app: InstalledApp) throws {
        guard let now = InstalledApp.read(at: app.path) else {
            throw InstallError("\(app.name) was moved or removed while its update was being prepared, so nothing was installed.")
        }
        guard now.version == app.version, now.build == app.build, now.bundleID == app.bundleID else {
            throw InstallError("\(app.name) changed while its update was being prepared (it is now version \(now.version ?? now.build ?? "?")), so it was left as it is. Check again.")
        }
    }

    /// What tells one installed copy of an app from another. Equal only when both copies are
    /// signed and really are the same: an unsigned app can't be compared, and never equals itself.
    struct Fingerprint: Equatable {
        var version: String?
        var build: String?
        var hash: Data?

        init(_ path: String) {
            let app = InstalledApp.read(at: path)
            (version, build) = (app?.version, app?.build)
            hash = CodeSignature.read(at: path)?.uniqueHash
        }

        static func == (a: Fingerprint, b: Fingerprint) -> Bool {
            a.hash != nil && a.hash == b.hash && a.version == b.version && a.build == b.build
        }
    }

    /// The processor types a bundle's main executable is built for. Empty when it can't be told.
    static func processors(of bundle: URL) -> Set<Int> {
        Set((Bundle(url: bundle)?.executableArchitectures ?? []).map(\.intValue))
    }

    /// False when a new copy would not run here, or would replace an Apple silicon app with an
    /// Intel-only one. Either means the source named the wrong file.
    static func canRun(_ new: Set<Int>, insteadOf old: Set<Int>, isArm: Bool = AppResolver.isArm) -> Bool {
        guard !new.isEmpty else { return true }
        let arm = NSBundleExecutableArchitectureARM64, intel = NSBundleExecutableArchitectureX86_64
        guard isArm else { return new.contains(intel) }
        return new.contains(arm) || (new.contains(intel) && !old.contains(arm))
    }

    // MARK: - Checksums

    /// Hex SHA-256 of a file, read in pieces so a large download is never held in memory.
    static func sha256(of file: URL) throws -> String {
        try digest(of: file, using: SHA256.self).map { String(format: "%02x", $0) }.joined()
    }

    /// Base64 SHA-512 of a file, the form electron-updater manifests use.
    static func sha512Base64(of file: URL) throws -> String {
        Data(try digest(of: file, using: SHA512.self)).base64EncodedString()
    }

    private static func digest<H: HashFunction>(of file: URL, using: H.Type) throws -> [UInt8] {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = H()
        while true {
            let chunk = try handle.read(upToCount: 4 * 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return Array(hasher.finalize())
    }

    // MARK: - Unpacking

    /// Unpacks a zip, tar archive or disk image. Returns the mount point for disk images.
    private static func unpack(
        _ archive: URL, into directory: URL, log: @escaping @Sendable (String) -> Void
    ) async throws -> URL? {
        let name = archive.lastPathComponent.lowercased()
        let kind = await Shell.run("/usr/bin/file", ["-b", archive.path]).stdout.lowercased()

        if kind.contains("html document") || kind.hasPrefix("xml") || kind.contains("json") {
            throw InstallError("The download address returned a web page instead of the app.")
        }
        let namedZip = name.hasSuffix(".zip")
        let namedTar = name.contains(".tar") || name.hasSuffix(".tgz") || name.hasSuffix(".tbz")
        var isDiskImage = name.hasSuffix(".dmg") || kind.contains("apple disk image")
        if !isDiskImage, !namedZip, !namedTar, !kind.hasPrefix("zip archive"), !kind.contains("xar archive") {
            // A disk image has no reliable signature at its start; ask the tool that opens them.
            isDiskImage = await Shell.run("/usr/bin/hdiutil", ["imageinfo", archive.path], timeout: 120).ok
        }
        if isDiskImage {
            let mount = directory.appendingPathComponent("volume")
            try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
            log("Opening disk image")
            func attach(_ image: URL) async -> ShellResult {
                await Shell.run("/usr/bin/hdiutil", [
                    "attach", image.path, "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount.path,
                ], timeout: 300)
            }
            var result = await attach(archive)
            if !result.ok {
                // A disk image with a licence agreement waits for someone to type "Y". Converting
                // it first drops the agreement step; the contents are unchanged.
                let converted = directory.appendingPathComponent("converted.cdr")
                let convert = await Shell.run("/usr/bin/hdiutil", [
                    "convert", archive.path, "-quiet", "-format", "UDTO", "-o", converted.path,
                ], timeout: 900)
                if convert.ok { result = await attach(converted) }
            }
            guard result.ok else { throw InstallError("The disk image could not be opened: \(result.failureSummary)") }
            return mount
        }
        if namedZip || kind.hasPrefix("zip archive") {
            log("Unpacking archive")
            let result = await Shell.run("/usr/bin/ditto", ["-x", "-k", archive.path, directory.path], timeout: 600)
            guard result.ok else { throw InstallError("The archive could not be unpacked: \(result.failureSummary)") }
            return nil
        }
        if namedTar || kind.contains("tar archive")
            || kind.contains("gzip compressed") || kind.contains("xz compressed") || kind.contains("bzip2 compressed") {
            log("Unpacking archive")
            let result = await Shell.run("/usr/bin/tar", ["-xf", archive.path, "-C", directory.path], timeout: 600)
            guard result.ok else { throw InstallError("The archive could not be unpacked: \(result.failureSummary)") }
            return nil
        }
        throw InstallError("This update comes as an installer TrueMacUpdater can't run unattended. Open the app and update it from its own menu.")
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
}
