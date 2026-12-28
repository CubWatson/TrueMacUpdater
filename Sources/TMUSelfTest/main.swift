import CryptoKit
import Foundation
@testable import TMUCore

// A small test runner with no dependencies, because XCTest and Swift Testing both need full Xcode.
// Run with: swift run tmu-selftest

var failures = 0
var checks = 0

// Live check of the self-update installer with a real, release-signed archive, installing over
// a scratch copy of the app:  tmu-selftest --live-selfupdate-install <archive.zip> <scratch/TrueMacUpdater.app>
if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--live-selfupdate-install" {
    let image = URL(fileURLWithPath: CommandLine.arguments[2])
    let target = URL(fileURLWithPath: CommandLine.arguments[3])
    let before = InstalledApp.read(at: target.path)?.version ?? "?"
    let signature = (try? String(contentsOfFile: image.path + ".sig", encoding: .utf8)) ?? ""
    let version = image.deletingPathExtension().lastPathComponent.split(separator: "-").last.map(String.init) ?? ""
    do {
        try await SelfUpdate.installArchive(
            at: image, signature: signature, expectedVersion: version, replacing: target,
            currentVersion: before, log: { print("  \($0)") })
        print("Updated \(before) → \(InstalledApp.read(at: target.path)?.version ?? "?")")
        exit(0)
    } catch {
        print("Refused: \(error.localizedDescription)")
        exit(1)
    }
}

// Live check of the release lookup against GitHub:  tmu-selftest --live-selfupdate
// Combine with TMU_RELEASES_REPO and TMU_PRETEND_VERSION to exercise the "newer" path.
if CommandLine.arguments.count == 2, CommandLine.arguments[1] == "--live-selfupdate" {
    let latest = await SelfUpdate.latestRelease()
    print("Repository: \(SelfUpdate.repository)")
    print("Latest release: \(latest.map { "\($0.version) at \($0.page)" } ?? "none found")")
    print("This copy: \(SelfUpdate.currentVersion)")
    print("Newer available: \((await SelfUpdate.newerRelease())?.version ?? "no")")
    exit(0)
}

// Live check of the download-flag clearing on a real, flagged app bundle (use a scratch copy):
//   tmu-selftest --live-gatekeeper /path/to/Copy.app
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--live-gatekeeper" {
    let path = CommandLine.arguments[2]
    print("Gatekeeper accepts it: \(await Gatekeeper.accepts(path))")
    print("Flag cleared: \(await Gatekeeper.clearDownloadFlagIfTrusted(path))")
    exit(0)
}

// Live check of the Sparkle installer against a real app, installing into a scratch folder so the
// real app is never touched:  tmu-selftest --live-sparkle /Applications/Some.app /tmp/scratch
if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--live-sparkle" {
    guard let target = InstalledApp.read(at: CommandLine.arguments[2]) else {
        print("Not an app: \(CommandLine.arguments[2])"); exit(2)
    }
    do {
        guard let update = try await Sparkle.check(target) else {
            print("\(target.name) \(target.version ?? "?") is current according to its feed."); exit(0)
        }
        print("Feed offers \(update.shortVersion) (build \(update.build)) from \(update.downloadURL)")
        let destination = URL(fileURLWithPath: CommandLine.arguments[3]).appendingPathComponent(target.fileName)
        try await Sparkle.install(update, over: target, destination: destination) { print("  \($0)") }
        let installed = InstalledApp.read(at: destination.path)
        print("Installed \(installed?.version ?? "?") (build \(installed?.build ?? "?")) to \(destination.path)")
        exit(installed?.build == update.build || installed?.version == update.shortVersion ? 0 : 1)
    } catch {
        print("Failed: \(error.localizedDescription)"); exit(1)
    }
}

// End-to-end check of the whole engine against a scratch folder of apps, so real apps are never
// touched:  tmu-selftest --live-e2e <scratch folder> [--without homebrew,mas,…] [--install]
//
// Put copies of apps in the scratch folder (lower their version in Info.plist to make them look
// out of date). The folder is scanned in place of /Applications. With --install, every update
// TrueMacUpdater installs itself (never Homebrew, the App Store or macOS) is installed over the
// scratch copy, and the version afterwards is printed.
if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--live-e2e" {
    let root = (CommandLine.arguments[2] as NSString).standardizingPath
    let real = AppScanner.defaultRoots.map { ($0 as NSString).standardizingPath }
    guard !real.contains(root), !root.hasPrefix("/Applications"), root.count > 1 else {
        print("Refusing: \(root) is a real applications folder."); exit(2)
    }
    var disabled = Set<Engine.SourceKind>()
    var install = false
    var rest = Array(CommandLine.arguments.dropFirst(3))
    while !rest.isEmpty {
        let argument = rest.removeFirst()
        if argument == "--install" { install = true }
        if argument == "--without", !rest.isEmpty {
            for name in rest.removeFirst().split(separator: ",") {
                guard let kind = Engine.SourceKind(rawValue: String(name)) else { print("Unknown source \(name)"); exit(2) }
                disabled.insert(kind)
            }
        }
    }
    var engine = Engine(roots: [root], disabled: disabled)
    // Its own memory of installs, so a scratch run leaves no trace in the real one.
    engine.installs = LookupCache(file: URL(fileURLWithPath: root + "/.installs.json"))
    let result = await engine.check()
    for record in result.apps {
        var status = ""
        switch record.status {
        case .upToDate: status = "up to date"
        case .updateAvailable(let version): status = "update → \(version)"
        case .unknown(let reason): status = reason.isEmpty ? "—" : reason
        }
        var source = record.management.label
        if case .untracked(let reason) = record.management { source = reason }
        print("\(record.name) \(record.version ?? "?") | \(source) | \(status)\(record.link.map { " | \($0.absoluteString)" } ?? "")")
    }
    for issue in result.issues { print("ISSUE \(issue.source.title): \(issue.message)") }
    let mine = result.updates.filter { ($0.appPath ?? "").hasPrefix(root + "/") }
    for item in mine {
        var detail = ""
        switch item.method {
        case .download(let download):
            detail = "\(download.url.absoluteString) sha256=\(download.sha256 != nil) sha512=\(download.sha512 != nil) team=\(download.expectedTeamID ?? "-")"
        case .sparkle(let update): detail = update.downloadURL.absoluteString
        case .manual(let page): detail = page.absoluteString
        default: break
        }
        print("ITEM \(item.name) \(item.installedVersion ?? "?") → \(item.availableVersion ?? "?") [\(item.method.badge)] \(detail)")
    }
    guard install else { exit(0) }
    let installable = mine.filter {
        switch $0.method {
        case .download, .sparkle: return true
        default: return false
        }
    }
    final class Count: @unchecked Sendable { var failed = 0 }
    let count = Count()
    // In place: the scratch copy shares its bundle id with the real app, which must not be quit.
    await engine.update(installable, runningApps: .updateInPlace) { event in
        switch event {
        case .started(let id): print("→ \(id)")
        case .log(_, let line): print("    \(line)")
        case .finished(let id, let outcome):
            if !outcome.isSuccess { count.failed += 1 }
            print("  \(outcome.isSuccess ? "✓" : "✗") \(id): \(outcome)")
        }
    }
    for item in installable {
        let now = item.appPath.flatMap(InstalledApp.read(at:))
        print("NOW \(item.name) \(now?.version ?? "?") (build \(now?.build ?? "?")) team \(now?.teamID ?? "-")")
    }
    exit(count.failed == 0 ? 0 : 1)
}

// Coverage sweep over the real catalogs, for apps that are not installed here:
//   tmu-selftest --live-sweep [sample size]
// Prints how many casks can be installed directly, how many Installomator labels are usable, and
// resolves a random sample of GitHub-based labels against GitHub to see how many end in a download.
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "--live-sweep" {
    let sample = CommandLine.arguments.count >= 3 ? Int(CommandLine.arguments[2]) ?? 30 : 30
    do {
        let catalog = try await CaskCatalog.load()
        let all = Array(catalog.casks.values).filter { !$0.disabled }
        let withApp = all.filter { !$0.appNames.isEmpty }
        let direct = withApp.filter { $0.directDownload != nil }
        print("Casks: \(all.count) enabled, \(withApp.count) install an app, \(direct.count) installable directly"
              + " (\(direct.filter { $0.sha256 != nil }.count) with a checksum, \(direct.filter { $0.sha256 == nil }.count) without)")
        print("  need Homebrew: \(withApp.filter { !$0.isSingleApp }.count); unversioned: \(withApp.filter { $0.version == "latest" }.count);"
              + " not for this Mac: \(withApp.filter { !$0.supportsThisMac }.count)")

        let labels = try await InstallomatorCatalog.load().labels
        let checkable = labels.filter(\.isCheckable)
        let installable = checkable.filter(\.isInstallable)
        print("Installomator: \(labels.count) labels read, \(checkable.count) can be checked, \(installable.count) can be installed,"
              + " \(checkable.count - installable.count) check-only")

        let caskNames = Set(withApp.flatMap(\.appNames).map { GitHubReleases.normalize(($0 as NSString).deletingPathExtension) })
        let beyond = installable.filter { !caskNames.contains(GitHubReleases.normalize($0.appName)) }
        print("  installable labels for apps no cask installs: \(beyond.count)")

        var picked = 0, noRelease = 0, noAsset = 0, errors = 0
        let github = installable.filter { if case .github = $0.url { return true } else { return false } }.shuffled().prefix(sample)
        for label in github {
            guard case .github(let owner, let repository)? = label.url else { continue }
            do {
                guard let release = try await GitHubReleases.latest("\(owner)/\(repository)") else {
                    noRelease += 1; print("  no release: \(label.key) (\(owner)/\(repository))"); continue
                }
                if let asset = InstallomatorCatalog.pickAsset(try await GitHubReleases.assets(of: release), label: label) {
                    picked += 1
                    print("  ok: \(label.key) \(release.version) \(asset.lastPathComponent)")
                } else {
                    noAsset += 1; print("  no file: \(label.key) \(release.tag)")
                }
            } catch {
                errors += 1; print("  error: \(label.key) \(error.localizedDescription)")
            }
        }
        print("GitHub sample of \(github.count): \(picked) resolved to a download, \(noAsset) had no matching file, \(noRelease) had no release, \(errors) errors")
        exit(0)
    } catch {
        print("Failed: \(error.localizedDescription)"); exit(1)
    }
}

func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: UInt = #line) {
    checks += 1
    if !condition() {
        failures += 1
        print("  ✗ line \(line): \(message)")
    }
}

/// The same as `expect`, for conditions that have to be awaited (an autoclosure cannot await).
func check(_ condition: Bool, _ message: String, line: UInt = #line) {
    expect(condition, message, line: line)
}

func section(_ name: String, _ body: () throws -> Void) {
    print("• \(name)")
    do { try body() } catch {
        failures += 1
        print("  ✗ threw \(error)")
    }
}

func app(
    _ file: String, id: String?, version: String?, build: String? = nil,
    feed: String? = nil, key: String? = nil, team: String? = nil, updater: BuiltInUpdater? = nil
) -> InstalledApp {
    InstalledApp(
        path: "/Applications/\(file)", name: (file as NSString).deletingPathExtension, bundleID: id,
        version: version, build: build, hasAppStoreReceipt: false,
        sparkleFeed: feed.flatMap(URL.init(string:)), sparklePublicKey: key, updater: updater, teamID: team)
}

// MARK: - Versions

section("Version ordering") {
    func less(_ a: String, _ b: String, line: UInt = #line) {
        expect(Version(a) < Version(b), "\(a) should be < \(b)", line: line)
        expect(!(Version(b) < Version(a)), "\(b) should not be < \(a)", line: line)
        expect(Version(a) != Version(b), "\(a) should differ from \(b)", line: line)
    }
    func same(_ a: String, _ b: String, line: UInt = #line) {
        expect(Version(a) == Version(b), "\(a) should equal \(b)", line: line)
        expect(Version(a).hashValue == Version(b).hashValue, "\(a) and \(b) should hash alike", line: line)
    }

    less("1.9", "1.10")
    less("5.2.1", "5.3.3")
    less("0.0.424", "0.0.425")
    less("2026.48.1", "2026.48.2")
    less("11.1.1", "12.0.0")
    less("1.214.0", "1.215.0.0")
    less("1.29.3", "1.31.0")
    less("16.115.2", "16.115.3")
    less("26.13.1_4", "26.14.0")
    less("1.5.7_1", "1.6.0")
    less("1.5.7", "1.5.7_1")
    less("9", "10")
    less("1.0", "1.0.1")
    less("99999999999999999999", "100000000000000000000")   // longer than Int64

    same("1.2", "1.2.0")
    same("1.2", "1.2.0.0")
    same("v1.2.3", "1.2.3")
    same("1.02", "1.2")
    same("2.0", "2.0")

    // Pre-releases sort below the release they lead up to.
    less("2.0-beta", "2.0")
    less("2.0-rc1", "2.0")
    less("2.0-alpha", "2.0-beta")
    less("2.0-beta", "2.0-rc1")
    less("1.2-beta", "1.2.0")
    less("1.2.0-beta", "1.2.1-beta")
    less("1.0-beta", "1.0.1")
    expect(Version("1.2.0-beta") == Version("1.2-beta"), "a zero before a pre-release word means nothing")
    expect(Version("1.2.0-beta").hashValue == Version("1.2-beta").hashValue, "…and equal versions hash alike")
    expect(Version("10.0-beta") != Version("1-beta"), "…but only whole zero parts are dropped")
    less("2.0b1", "2.0")
    less("2.0b1", "2.0b2")
    // ...but a bare letter suffix is a later build, as Homebrew treats it.
    less("1.25", "1.25b")
    less("1.25a", "1.25b")
    less("1.0.2a", "1.0.3")

    expect(Version("1.2.3").isComparable, "numeric versions are comparable")
    expect(!Version("latest").isComparable, "'latest' is not comparable")
    expect(!Version("").isComparable, "empty is not comparable")
}

// MARK: - Catalog

let catalogJSON = """
[
 {"token":"zed","name":["Zed"],"version":"1.31.0","homepage":"https://zed.dev/","url":"https://github.com/zed-industries/zed/releases/download/v1.31.0/Zed-aarch64.dmg",
  "auto_updates":true,"disabled":false,
  "artifacts":[{"uninstall":[{"quit":"dev.zed.Zed"}]},{"app":["Zed.app"],"target":"/Applications/Zed.app"},{"zap":[{"trash":["~/Library/Preferences/dev.zed.Zed.plist"]}]}]},
 {"token":"zed@preview","name":["Zed Preview"],"version":"1.32.0","homepage":"https://zed.dev/","url":"https://zed.dev/x.dmg",
  "artifacts":[{"app":["Zed Preview.app"]},{"zap":[{"trash":["~/Library/Preferences/dev.zed.Zed-Preview.plist"]}]}]},
 {"token":"firefox","name":["Mozilla Firefox"],"version":"161.0.1","homepage":"https://www.mozilla.org/firefox/","url":"https://download-installer.cdn.mozilla.net/f.dmg",
  "artifacts":[{"app":["Firefox.app"]},{"zap":[{"trash":["~/Library/Preferences/org.mozilla.firefox.plist"]}]}]},
 {"token":"firefox@beta","name":["Mozilla Firefox Beta"],"version":"162.0b5","homepage":"https://www.mozilla.org/firefox/","url":"https://download-installer.cdn.mozilla.net/b.dmg",
  "artifacts":[{"app":["Firefox.app"]},{"zap":[{"trash":["~/Library/Preferences/org.mozilla.firefox.plist"]}]}]},
 {"token":"firefox@esr","name":["Mozilla Firefox ESR"],"version":"153.8.0","homepage":"https://www.mozilla.org/firefox/","url":"https://download-installer.cdn.mozilla.net/e.dmg",
  "artifacts":[{"app":["Firefox.app"]},{"zap":[{"trash":["~/Library/Preferences/org.mozilla.firefox.plist"]}]}]},
 {"token":"zen","name":["Zen Browser"],"version":"1.25b","homepage":"https://zen-browser.app/","url":"https://github.com/zen-browser/desktop/releases/z.dmg",
  "artifacts":[{"app":["Zen.app"]},{"zap":[{"trash":["~/Library/Preferences/app.zen-browser.zen.plist"]}]}]},
 {"token":"irbis-zen","name":["Zen"],"version":"0.31.2","homepage":"https://example.org/","url":"https://example.org/z.dmg",
  "artifacts":[{"app":["Zen.app"]}]},
 {"token":"grammarly-desktop","name":["Grammarly Desktop"],"version":"1.215.0.0","homepage":"https://www.grammarly.com/desktop","url":"https://download-mac.grammarly.com/G.dmg",
  "artifacts":[{"app":["Grammarly Installer.app",{"target":"Grammarly Desktop.app"}]}]},
 {"token":"mountain-duck","name":["Mountain Duck"],"version":"5.4.0,30093","homepage":"https://mountainduck.io/","url":"https://dist.mountainduck.io/m.zip",
  "artifacts":[{"app":["Mountain Duck.app"]}]},
 {"token":"buildy","name":["Buildy"],"version":"4821","homepage":"https://buildy.example/","url":"https://buildy.example/b.zip",
  "artifacts":[{"app":["Buildy.app"]}]},
 {"token":"rolling","name":["Rolling"],"version":"latest","homepage":"https://rolling.example/","url":"https://rolling.example/r.zip",
  "artifacts":[{"app":["Rolling.app"]}]},
 {"token":"retired","name":["Retired"],"version":"3.0","homepage":"https://retired.example/","url":"https://retired.example/r.zip","disabled":true,
  "artifacts":[{"app":["Retired.app"]}]},
 {"token":"generic","name":["Notes"],"version":"9.0","homepage":"https://somebody-else.example/","url":"https://somebody-else.example/n.zip",
  "artifacts":[{"app":["Notes Pro.app"]}]},
 {"token":"split","name":["Split"],"version":"2.0","homepage":"https://split.example/","url":"https://split.example/s.zip",
  "variations":{"arm64_golden_gate":{"version":"2.5"},"arm64_tahoe":{"version":"2.5"},"arm64_sequoia":{"version":"2.5"},"arm64_sonoma":{"version":"2.5"},
                "golden_gate":{"version":"1.9"},"tahoe":{"version":"1.9"},"sequoia":{"version":"1.9"},"sonoma":{"version":"1.9"}},
  "artifacts":[{"app":["Split.app"]}]}
]
"""

section("Catalog parsing and matching") {
    let catalog = try CaskCatalog.parse(Data(catalogJSON.utf8))
    expect(catalog.count == 14, "all casks parse (got \(catalog.count))")

    // Verified by bundle identifier.
    let zed = catalog.match(app("Zed.app", id: "dev.zed.Zed", version: "1.29.3", build: "20261120.153417"))
    expect(zed?.cask.token == "zed", "Zed matches the zed cask")
    expect(zed?.confidence == .verified, "Zed is verified by bundle id")

    // Several channels share an app name: the stable one wins.
    let firefox = catalog.match(app("Firefox.app", id: "org.mozilla.firefox", version: "160.0"))
    expect(firefox?.cask.token == "firefox", "Firefox picks the stable channel (got \(firefox?.cask.token ?? "nil"))")
    expect(firefox?.confidence == .verified, "Firefox is verified")

    // Two unrelated casks share a file name: only the one with evidence matches.
    let zen = catalog.match(app("Zen.app", id: "app.zen-browser.zen", version: "1.25b"))
    expect(zen?.cask.token == "zen", "Zen Browser is not confused with irbis-zen")
    // ...and with no evidence either way, TrueMacUpdater refuses to guess.
    expect(catalog.match(app("Zen.app", id: "com.unrelated.zen", version: "1.0")) == nil, "ambiguous name-only match is refused")

    // Renamed with `target:`.
    let grammarly = catalog.match(app("Grammarly Desktop.app", id: "com.grammarly.ProjectLlama", version: "1.214.0"))
    expect(grammarly?.cask.token == "grammarly-desktop", "target: rename is honoured")
    expect(grammarly?.confidence == .verified, "Grammarly is verified by vendor domain")
    expect(catalog.match(app("Grammarly Installer.app", id: "x", version: "1")) == nil, "the pre-rename name does not match")

    // Name-only: a single candidate, no proof.
    let generic = catalog.match(app("Notes Pro.app", id: "com.acme.notespro", version: "8.0"))
    expect(generic?.confidence == .nameOnly, "a lone name match is flagged nameOnly")

    expect(catalog.match(app("Retired.app", id: "x.y.z", version: "1.0")) == nil, "disabled casks never match")
    expect(catalog.match(app("Nothing.app", id: "x.y.z", version: "1.0")) == nil, "unknown apps do not match")
    expect(catalog.match(app("zed.APP", id: "dev.zed.Zed", version: "1.0"))?.cask.token == "zed", "file-name match ignores case")

    // Identifier boundaries.
    expect(CaskCatalog.containsIdentifier("dev.zed.zed", in: "~/library/preferences/dev.zed.zed.plist"), "identifier before a dot matches")
    expect(!CaskCatalog.containsIdentifier("dev.zed.zed", in: "~/library/preferences/dev.zed.zed-preview.plist"), "longer identifier does not match")
    expect(!CaskCatalog.containsIdentifier("zed.zed", in: "dev.zed.zed"), "suffix of an identifier does not match")
    expect(!CaskCatalog.hasEvidence(for: app("X.app", id: "com.apple.Thing", version: "1"), in: catalog.cask("zed")!), "com.apple is never domain evidence")

    // Platform variations apply to this Mac.
    #if arch(arm64)
    if CaskCatalog.platformKey() != nil {
        expect(catalog.cask("split")?.version == "2.5", "arm64 variation applied (got \(catalog.cask("split")?.version ?? "nil"))")
    }
    #endif
    expect(CaskCatalog.platformKey(major: 15)?.hasSuffix("sequoia") == true, "macOS 15 maps to sequoia")
    expect(CaskCatalog.platformKey(major: 99) == nil, "unknown macOS has no variation key")
}

section("Deciding whether an app is outdated") {
    let catalog = try CaskCatalog.parse(Data(catalogJSON.utf8))
    func outdated(_ token: String, _ file: String, _ version: String?, build: String? = nil) -> Bool? {
        CaskCatalog.isOutdated(app: app(file, id: nil, version: version, build: build), cask: catalog.cask(token)!)
    }
    expect(outdated("zed", "Zed.app", "1.29.3", build: "20261120.153417") == true, "older Zed is outdated even with a date-style build")
    expect(outdated("zed", "Zed.app", "1.31.0") == false, "same version is current")
    expect(outdated("zed", "Zed.app", "1.32.0") == false, "newer than the catalog is current")
    expect(outdated("mountain-duck", "Mountain Duck.app", "5.4.0", build: "30093") == false, "version,build casks compare on the visible part")
    expect(outdated("mountain-duck", "Mountain Duck.app", "5.3.9") == true, "older Mountain Duck is outdated")
    expect(outdated("buildy", "Buildy.app", "3.2", build: "4821") == false, "cask versioned by build number matches the build")
    expect(outdated("rolling", "Rolling.app", "1.0") == nil, "unversioned casks can't be compared")
    expect(outdated("zed", "Zed.app", nil) == nil, "an app with no version can't be compared")
    expect(outdated("zen", "Zen.app", "1.25b") == false, "letter-suffixed versions compare equal to themselves")
}

// MARK: - Command output parsers

section("softwareupdate parsing") {
    let listing = """
    Software Update Tool

    Finding available software
    Software Update found the following new or updated software:
    * Label: macOS Sequoia 15.3.1-24D70
    \tTitle: macOS Sequoia 15.3.1, Version: 15.3.1, Size: 6235920KiB, Recommended: YES, Action: restart,
    * Label: Command Line Tools for Xcode-16.2
    \tTitle: Command Line Tools for Xcode, Version: 16.2, Size: 733000KiB, Recommended: YES,
    * Label: Safari18.3SequoiaAuto-18.3
    \tTitle: Safari, Version: 18.3, Size: 190000KiB, Recommended: YES,
    * Label: Pro Video Formats, Codecs-2.3
    \tTitle: Pro Video Formats, Codecs, Version: 2.3, Size: 9000KiB, Recommended: NO,
    """
    let updates = SystemUpdates.parse(listing)
    let shutsDown = SystemUpdates.parse("* Label: Firmware-1\n\tTitle: Firmware, Version: 1, Size: 1KiB, Recommended: YES, Action: shut down, \n")
    expect(shutsDown.first?.needsRestart == true, "an update that shuts the Mac down is treated like a restart")
    expect(updates.count == 4, "four updates parsed (got \(updates.count))")
    expect(updates.first?.label == "macOS Sequoia 15.3.1-24D70", "label kept verbatim")
    expect(updates.first?.title == "macOS Sequoia 15.3.1", "title parsed")
    expect(updates.first?.version == "15.3.1", "version parsed")
    expect(updates.first?.needsRestart == true, "restart detected")
    expect(updates.dropFirst().first?.needsRestart == false, "non-restart update detected")
    expect(updates.last?.title == "Pro Video Formats, Codecs", "a title containing a comma survives")
    expect(updates.last?.version == "2.3", "version after a comma-title parsed")
    expect(SystemUpdates.parse("Software Update Tool\n\nFinding available software\nNo new software available.").isEmpty, "no updates parses as empty")
}

section("Homebrew outdated parsing") {
    let json = """
    ==> Auto-updating Homebrew...
    {"formulae":[{"name":"fastfetch","installed_versions":["2.71.0"],"current_version":"2.72.0","pinned":false,"pinned_version":null},
                 {"name":"node","installed_versions":["26.13.0","26.13.1_4"],"current_version":"26.14.0","pinned":true,"pinned_version":"26.13.1_4"}],
     "casks":[{"name":"calibre","installed_versions":["9.18.0"],"current_version":"9.19.0"}]}
    """
    let parsed = try Homebrew.parseOutdated(json)
    expect(parsed.formulae.count == 2, "two formulae")
    expect(parsed.formulae[0].current == "2.72.0", "current version parsed")
    expect(parsed.formulae[1].installed == "26.13.1_4", "newest installed version is used")
    expect(parsed.formulae[1].pinned, "pinned flag parsed")
    expect(parsed.casks.first?.name == "calibre", "cask parsed")
    expect(parsed.casks.first?.pinned == false, "a cask without a pinned field isn't pinned")
    let pinnedCask = try Homebrew.parseOutdated(#"{"formulae":[],"casks":[{"name":"zed","installed_versions":["1.0"],"current_version":"1.1","pinned":true,"pinned_version":"1.0"}]}"#)
    expect(pinnedCask.casks.first?.pinned == true, "a pinned cask is recognised (Homebrew 7)")
    expect((try? Homebrew.parseOutdated("Error: nope")) == nil, "garbage throws")
}

section("mas outdated parsing") {
    let lines = """
    {"adamID":784801555,"bundleID":"com.microsoft.onenote.mac","name":"Microsoft OneNote","newVersion":"16.115.3","version":"16.115.2","path":"/System/Volumes/Data/Applications/Microsoft OneNote.app"}
    {"adamID":462054704,"bundleID":"com.microsoft.Word","name":"Microsoft Word","newVersion":"16.115.3","version":"16.115.2","path":"/Applications/Microsoft Word.app"}
    """
    let pending = AppStore.parseOutdated(lines)
    expect(pending.count == 2, "one object per line parses")
    expect(pending.first?.appID == "784801555", "numeric id becomes a string")
    expect(pending.first?.path == "/Applications/Microsoft OneNote.app", "data-volume prefix is removed")
    expect(pending.last?.available == "16.115.3", "new version parsed")
    expect(AppStore.parseOutdated("[\(lines.split(separator: "\n").joined(separator: ","))]").count == 2, "array form parses")
    expect(AppStore.parseOutdated("").isEmpty, "empty output parses as nothing")
    expect(AppStore.wasCancelledDownload(ShellResult(status: 1, stdout: "", stderr: "Error: Download cancelled for Microsoft Outlook (16.115.3)")),
           "a cancelled download is recognised")
    expect(!AppStore.wasCancelledDownload(ShellResult(status: 1, stdout: "", stderr: "Error: Not signed in")), "other errors are not")
}

section("npm outdated parsing") {
    let root: [String: Any] = [
        "typescript": ["current": "5.9.2", "wanted": "5.9.3", "latest": "6.0.1", "location": "x"],
        "same": ["current": "1.0.0", "wanted": "1.0.0", "latest": "1.0.0"],
        "linked": ["wanted": "linked", "latest": "2.0.0"],
    ]
    let pending = Npm.parseOutdated(root)
    expect(pending.count == 1 && pending.first?.package == "typescript", "only genuinely outdated packages are returned")
    expect(pending.first?.latest == "6.0.1", "latest, not wanted, is the target")

    // Which packages came with Homebrew's Node is told by where their files are.
    let fm = FileManager.default
    let prefix = fm.temporaryDirectory.appendingPathComponent("tmu-npm-\(UUID().uuidString)/opt/homebrew").resolvingSymlinksInPath()
    defer { try? fm.removeItem(at: prefix.deletingLastPathComponent().deletingLastPathComponent()) }
    let cellar = prefix.appendingPathComponent("Cellar/node/26.0.0")
    for folder in ["bin", "lib/node_modules/corepack"] {
        try fm.createDirectory(at: cellar.appendingPathComponent(folder), withIntermediateDirectories: true)
        try fm.createDirectory(at: prefix.appendingPathComponent((folder as NSString).deletingLastPathComponent.isEmpty ? folder : "lib/node_modules"), withIntermediateDirectories: true)
    }
    try Data().write(to: cellar.appendingPathComponent("bin/npm"))
    try fm.createSymbolicLink(at: prefix.appendingPathComponent("bin/npm"), withDestinationURL: cellar.appendingPathComponent("bin/npm"))
    let npm = Npm(npm: prefix.path + "/bin/npm")
    let corepack = prefix.appendingPathComponent("lib/node_modules/corepack")
    expect(npm.isBundled("npm"), "Homebrew updates its Node's npm")
    expect(!npm.isBundled("typescript"), "an ordinary package is npm's to update")
    try fm.createDirectory(at: corepack, withIntermediateDirectories: true)
    expect(!npm.isBundled("corepack"), "a corepack installed with npm is not part of Homebrew's Node")
    try fm.removeItem(at: corepack)
    try fm.createSymbolicLink(at: corepack, withDestinationURL: cellar.appendingPathComponent("lib/node_modules/corepack"))
    expect(npm.isBundled("corepack"), "a corepack that links into the Cellar is")
}

section("pnpm output parsing") {
    // Real output of pnpm 12.23.0, paths shortened.
    let list = """
    [
      {
        "path": "/scratch/global/v11",
        "private": true,
        "dependencies": {
          "cowsay": { "from": "cowsay", "version": "1.5.0", "path": "/scratch/global/v11/87ef-1/node_modules/cowsay" },
          "semver": { "from": "semver", "version": "7.5.0", "path": "/scratch/global/v11/87ef-0/node_modules/semver" }
        }
      }
    ]
    """
    expect(Pnpm.parseInstalled(list) == ["cowsay": "1.5.0", "semver": "7.5.0"], "global packages and versions are read")
    expect(Pnpm.parseInstalled("[]") == [:], "nothing installed is an answer")
    expect(Pnpm.parseInstalled("Legend: …") == nil, "text that isn't JSON is not")

    let outdated = """
    {
      "cowsay": { "current": "1.5.0", "latest": "1.6.0", "wanted": "1.5.0", "isDeprecated": false, "dependencyType": "dependencies" },
      "semver": { "current": "7.5.0", "latest": "7.8.6", "wanted": "7.5.0", "isDeprecated": false, "dependencyType": "dependencies" }
    }
    """
    let pending = try Pnpm.parseOutdated(outdated)
    expect(pending == [.init(package: "cowsay", installed: "1.5.0", latest: "1.6.0"), .init(package: "semver", installed: "7.5.0", latest: "7.8.6")],
           "outdated packages are read, in order")
    let none = try Pnpm.parseOutdated("{}")
    expect(none.isEmpty, "an empty object means everything is current")
    // Offline, pnpm puts the error where the packages would be. It must not read as "all current".
    var message = ""
    do { _ = try Pnpm.parseOutdated(#"{"error":{"code":"ERR_PNPM_OUTDATED_REGISTRY_ERROR","message":"Failed to fetch metadata for \"semver\""}}"#) }
    catch { message = error.localizedDescription }
    expect(message.contains("Failed to fetch"), "a failed check is an error, not 'nothing outdated' (\(message))")
    var threw = false
    do { _ = try Pnpm.parseOutdated("") } catch { threw = true }
    expect(threw, "no output at all is an error too")
    expect(Pnpm.isPnpm("pnpm") && Pnpm.isPnpm("@pnpm/exe") && !Pnpm.isPnpm("pnpm-tools"), "pnpm knows itself by both its names")

    let empty = FileManager.default.temporaryDirectory.appendingPathComponent("tmu-no-pnpm-\(UUID().uuidString)").path
    expect(Pnpm.locate(home: empty) == nil, "pnpm is left alone where it has installed nothing globally")
}

// MARK: - Sparkle

section("Sparkle feed parsing") {
    let feed = """
    <?xml version="1.0" encoding="utf-8"?>
    <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
      <channel>
        <item>
          <title>3.0 beta</title>
          <sparkle:channel>beta</sparkle:channel>
          <sparkle:version>300</sparkle:version>
          <sparkle:shortVersionString>3.0b1</sparkle:shortVersionString>
          <enclosure url="https://example.com/App-3.0b1.zip" length="10" type="application/octet-stream"/>
        </item>
        <item>
          <title>2.5</title>
          <sparkle:version>250</sparkle:version>
          <sparkle:shortVersionString>2.5</sparkle:shortVersionString>
          <sparkle:minimumSystemVersion>999.0</sparkle:minimumSystemVersion>
          <enclosure url="https://example.com/App-2.5.zip" length="10"/>
        </item>
        <item>
          <title>2.1</title>
          <sparkle:minimumSystemVersion>12.0</sparkle:minimumSystemVersion>
          <enclosure url="App-2.1.zip" sparkle:version="210" sparkle:shortVersionString="2.1"
                     sparkle:edSignature="c2ln" length="12345" type="application/octet-stream"/>
          <sparkle:deltas>
            <enclosure url="https://example.com/delta.delta" sparkle:version="210" sparkle:deltaFrom="200" length="5"/>
          </sparkle:deltas>
        </item>
        <item>
          <title>2.0</title>
          <sparkle:version>200</sparkle:version>
          <sparkle:shortVersionString>2.0</sparkle:shortVersionString>
          <enclosure url="https://example.com/App-2.0.zip" length="10"/>
        </item>
        <item>
          <title>Windows build</title>
          <enclosure url="https://example.com/App.exe" sparkle:version="900" sparkle:os="windows" length="10"/>
        </item>
      </channel>
    </rss>
    """
    let items = Sparkle.parseFeed(Data(feed.utf8))
    expect(items.count == 5, "five items parsed (got \(items.count))")
    let feedURL = URL(string: "https://example.com/updates/appcast.xml")!

    let old = app("App.app", id: "com.example.app", version: "2.0", build: "200")
    let update = Sparkle.newestUpdate(in: items, for: old, feedURL: feedURL, systemVersion: "15.0")
    expect(update?.shortVersion == "2.1", "skips beta channel, too-new OS and Windows builds (got \(update?.shortVersion ?? "nil"))")
    expect(update?.build == "210", "build parsed from the enclosure attribute")
    expect(update?.downloadURL.absoluteString == "https://example.com/updates/App-2.1.zip", "relative URL resolved against the feed, delta ignored")
    expect(update?.edSignature == "c2ln", "signature parsed")
    expect(update?.expectedLength == 12345, "length parsed")

    let current = app("App.app", id: "com.example.app", version: "2.1", build: "210")
    expect(Sparkle.newestUpdate(in: items, for: current, feedURL: feedURL, systemVersion: "15.0") == nil, "current app has no update")
    let newer = app("App.app", id: "com.example.app", version: "2.2", build: "220")
    expect(Sparkle.newestUpdate(in: items, for: newer, feedURL: feedURL, systemVersion: "15.0") == nil, "never offers a downgrade")
    expect(Sparkle.newestUpdate(in: items, for: old, feedURL: feedURL, systemVersion: "11.0") == nil, "an OS too old for 2.1 is not offered it")
    expect(Sparkle.parseFeed(Data("not xml".utf8)).isEmpty, "garbage feed parses as empty")
}

section("Sparkle's rules about who gets an update") {
    func item(_ version: String, _ extra: String = "") -> String {
        "<item><sparkle:version>\(version)</sparkle:version>\(extra)<enclosure url=\"https://example.com/App-\(version).zip\" length=\"1\"/></item>"
    }
    func offered(_ items: [String], to build: String, system: String = "15.3", isArm: Bool = true) -> SparkleUpdate? {
        let feed = "<rss xmlns:sparkle=\"http://www.andymatuschak.org/xml-namespaces/sparkle\"><channel>\(items.joined())</channel></rss>"
        return Sparkle.newestUpdate(in: Sparkle.parseFeed(Data(feed.utf8)), for: app("App.app", id: "com.example.app", version: build, build: build),
                                    feedURL: URL(string: "https://example.com/appcast.xml")!, systemVersion: system, isArm: isArm)
    }
    let forOld = item("3.0", "<sparkle:maximumSystemVersion>14.99</sparkle:maximumSystemVersion>")
    expect(offered([forOld, item("2.0")], to: "1.0")?.build == "2.0", "an update for older systems only is passed over")
    expect(offered([forOld, item("2.0")], to: "1.0", system: "14.5")?.build == "3.0", "…and offered on one of those")
    let forArm = item("3.0", "<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>")
    expect(offered([forArm, item("2.0")], to: "1.0", isArm: false)?.build == "2.0", "an Apple silicon update isn't offered on Intel")
    expect(offered([forArm, item("2.0")], to: "1.0", isArm: true)?.build == "3.0", "…and is on Apple silicon")

    // The example in Sparkle's documentation: 2.0 is a major upgrade, 1.9.4 the last of the old line.
    let major = item("2.0", "<sparkle:minimumAutoupdateVersion>2.0</sparkle:minimumAutoupdateVersion>")
    let first = offered([major, item("1.9.4")], to: "1.9")
    expect(first?.build == "1.9.4" && first?.isMajorUpgrade == false, "the last update of the installed major version goes first")
    let then = offered([major, item("1.9.4")], to: "1.9.4")
    expect(then?.build == "2.0" && then?.isMajorUpgrade == true, "then the major upgrade, marked as one")
    let within = offered([item("2.1", "<sparkle:minimumAutoupdateVersion>2.0</sparkle:minimumAutoupdateVersion>")], to: "2.0")
    expect(within?.build == "2.1" && within?.isMajorUpgrade == false, "for someone already on 2.0, 2.1 is an ordinary update")
}

section("A feed that isn't a feed") {
    let subject = app("Thing.app", id: "com.acme.thing", version: "1.0", build: "10")
    let feedURL = URL(string: "https://updates.example.com/appcast.xml")!
    var threw = false
    do { _ = try Sparkle.newestUpdate(inFeed: Data("<html><body>This domain is for sale</body></html>".utf8), for: subject, feedURL: feedURL) } catch { threw = true }
    expect(threw, "a web page served where the feed used to be is 'couldn't be read', not 'up to date'")
    threw = false
    do { _ = try Sparkle.newestUpdate(inFeed: Data(), for: subject, feedURL: feedURL) } catch { threw = true }
    expect(threw, "an empty answer is 'couldn't be read'")
    let real = Data("""
    <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>
    <item><sparkle:version>5</sparkle:version><sparkle:shortVersionString>0.9</sparkle:shortVersionString>
    <enclosure url="https://updates.example.com/Thing-0.9.zip" length="1"/></item></channel></rss>
    """.utf8)
    let none = try Sparkle.newestUpdate(inFeed: real, for: subject, feedURL: feedURL)
    expect(none == nil, "a real feed with nothing newer is up to date")
}

section("Sparkle signature verification") {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tmu-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let archive = directory.appendingPathComponent("update.zip")
    let payload = Data("pretend this is an app archive".utf8)
    try payload.write(to: archive)

    let key = Curve25519.Signing.PrivateKey()
    let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
    let signature = try key.signature(for: payload).base64EncodedString()

    func update(_ signature: String?) -> SparkleUpdate {
        SparkleUpdate(downloadURL: URL(string: "https://example.com/u.zip")!, build: "2", shortVersion: "2",
                      edSignature: signature, expectedLength: nil)
    }

    expect((try? Sparkle.verifyEdSignature(archive: archive, update: update(signature), publicKey: publicKey)) == true, "a valid signature verifies")
    expect((try? Sparkle.verifyEdSignature(archive: archive, update: update(signature), publicKey: nil)) == false, "no key means 'not verified', not an error")

    let other = try Curve25519.Signing.PrivateKey().signature(for: payload).base64EncodedString()
    expect((try? Sparkle.verifyEdSignature(archive: archive, update: update(other), publicKey: publicKey)) == nil, "a signature from another key is rejected")
    expect((try? Sparkle.verifyEdSignature(archive: archive, update: update(nil), publicKey: publicKey)) == nil, "a missing signature is rejected when the app has a key")

    try Data("tampered".utf8).write(to: archive)
    expect((try? Sparkle.verifyEdSignature(archive: archive, update: update(signature), publicKey: publicKey)) == nil, "a tampered download is rejected")
}

// MARK: - Plumbing

section("Output line handling") {
    var splitter = LineSplitter()
    var lines = splitter.feed(Data("one\ntwo\r\nthr".utf8))
    lines += splitter.feed(Data("ee\rprogress 50%\rprogress 100%\n".utf8))
    lines += splitter.flush()
    expect(lines == ["one", "two", "three", "progress 50%", "progress 100%"], "splits on \\n and \\r across chunks (got \(lines))")
    expect(LineSplitter.stripANSI("\u{1B}[1;32m==>\u{1B}[0m Done") == "==> Done", "colour codes are removed")

    let failed = ShellResult(status: 1, stdout: "Downloading\n", stderr: "Warning: x\nError: Cask 'foo' is unavailable\n==> cleanup\n")
    expect(failed.failureSummary == "Error: Cask 'foo' is unavailable", "the Error: line is preferred as the summary")
    expect(ShellResult(status: 2, stdout: "", stderr: "").failureSummary.contains("2"), "an empty failure still says something")

    expect(Askpass.wasCancelled(ShellResult(status: 1, stdout: "", stderr: "sudo: no password was provided")), "cancelled sudo is recognised")
    expect(!Askpass.wasCancelled(ShellResult(status: 1, stdout: "", stderr: "Error: disk full")), "other failures are not 'cancelled'")
}

print("• Commands that hang")
do {
    // All at once: each one mostly waits.
    @Sendable func timed(_ script: String, timeout: TimeInterval? = nil) async -> (result: ShellResult, seconds: Double) {
        let start = Date()
        let result = await Shell.run("/bin/sh", ["-c", script], timeout: timeout)
        return (result, Date().timeIntervalSince(start))
    }
    async let stuckRun = timed("echo started; sleep 20 & wait", timeout: 1)
    async let stubbornRun = timed("trap '' TERM; sleep 25; sleep 25", timeout: 1)
    async let daemonRun = timed("sleep 20 & echo done")
    let ((stuck, took), (stubborn, stubbornTook), (daemon, waited)) = await (stuckRun, stubbornRun, daemonRun)
    expect(took < 10, "a command that outlives its time limit is given up on, children included (took \(Int(took))s)")
    expect(!stuck.ok, "…and counts as failed")
    expect(stuck.stdout == "started\n", "…keeping what it printed")
    expect(stuck.failureSummary.contains("didn’t finish"), "…and says it ran out of time (\(stuck.failureSummary))")

    expect(stubbornTook < 15 && !stubborn.ok, "a command that ignores being asked to stop is stopped anyway (took \(Int(stubbornTook))s)")

    // A command that finishes but leaves something running in the background is finished.
    expect(waited < 10 && daemon.ok && daemon.stdout == "done\n",
           "a background process left behind doesn't hold up a finished command (took \(Int(waited))s)")
    let here = await Shell.run("/bin/pwd", [], directory: "/usr/bin")
    expect(here.stdout == "/usr/bin\n", "a command can be run in a given folder")
}

section("Password pipe") {
    guard let credentials = AdminPassword("correct horse battery") else {
        expect(false, "the pipe could be created")
        return
    }
    let environment = Askpass.environment(reason: "run a test", credentials: credentials)
    let script = environment["SUDO_ASKPASS"] ?? ""
    expect(FileManager.default.isExecutableFile(atPath: script), "the askpass script exists and is executable")

    func ask() -> ShellResult {
        // Shell.run is async; a plain Process keeps this test synchronous.
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: script)
        process.environment = environment
        process.standardOutput = pipe
        process.standardInput = FileHandle.nullDevice
        try? process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return ShellResult(status: process.terminationStatus, stdout: String(decoding: data, as: UTF8.self), stderr: "")
    }
    expect(ask().stdout == "correct horse battery\n", "sudo's askpass script receives the password")
    expect(ask().stdout == "correct horse battery\n", "and again for a second request in the same run")

    let attributes = try FileManager.default.attributesOfItem(atPath: credentials.pipePath)
    expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600, "the pipe is readable only by its owner")

    credentials.invalidate()
    expect(!FileManager.default.fileExists(atPath: credentials.pipePath), "invalidating removes the pipe")
    credentials.invalidate()   // must be safe to repeat
    let abandoned = FileManager.default.temporaryDirectory.appendingPathComponent("tmu-pipes-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: abandoned) }
    for name in ["askpass-1.pipe", "askpass.sh", "settings.json"] { try Data().write(to: abandoned.appendingPathComponent(name)) }
    AdminPassword.removeAbandonedPipes(in: abandoned)
    var left = try FileManager.default.contentsOfDirectory(atPath: abandoned.path).sorted()
    expect(left.count == 3, "a recent pipe may be in use and is kept")
    AdminPassword.removeAbandonedPipes(in: abandoned, olderThan: -1)
    left = try FileManager.default.contentsOfDirectory(atPath: abandoned.path).sorted()
    expect(left == ["askpass.sh", "settings.json"], "an old one is removed, and nothing else")
    expect(Askpass.environment(reason: "x")["TMU_ASKPASS_PIPE"] == nil, "no pipe is advertised without credentials")
}

section("Release lookup for TrueMacUpdater itself") {
    func json(_ fields: String) -> Data { Data("{\(fields)}".utf8) }
    let release = SelfUpdate.parse(json(#""tag_name":"v1.4.2","html_url":"https://github.com/CubWatson/TrueMacUpdater/releases/tag/v1.4.2","draft":false,"prerelease":false"#))
    expect(release?.version == "1.4.2", "the v prefix is removed from the tag")
    expect(release?.page.absoluteString == "https://github.com/CubWatson/TrueMacUpdater/releases/tag/v1.4.2", "the release page is taken from the response")
    expect(SelfUpdate.parse(json(#""tag_name":"2.0.0""#))?.page == SelfUpdate.releasePage(for: "2.0.0"), "a missing page falls back to the tag's page")
    expect(SelfUpdate.parse(json(#""tag_name":"v2.0.0","html_url":"https://evil.example/download""#))?.page.host == "github.com", "a page outside GitHub is never used")
    expect(SelfUpdate.parse(json(#""tag_name":"v2.0.0","prerelease":true"#)) == nil, "pre-releases are ignored")
    expect(SelfUpdate.parse(json(#""tag_name":"v2.0.0","draft":true"#)) == nil, "drafts are ignored")
    expect(SelfUpdate.parse(json(#""tag_name":"nightly""#)) == nil, "a tag with no version is ignored")
    expect(SelfUpdate.parse(Data("Not Found".utf8)) == nil, "an error page is ignored")
    expect(SelfUpdate.releasePage(for: "1.1.0").absoluteString.hasSuffix("/releases/tag/v1.1.0"), "a version maps to its release page")
    expect(Version("1.2.0") > Version(Engine.version) || Version(Engine.version) >= Version("1.2.0"), "the running version is comparable")
}

section("TrueMacUpdater's own cask is not offered as an update") {
    expect(Engine.isOwnCask("truemacupdater"), "the bare token is recognised")
    expect(Engine.isOwnCask("cubwatson/tmu/truemacupdater"), "the fully qualified name is recognised")
    expect(Engine.isOwnCask("cubwatson/truemacupdater/truemacupdater"), "so is the name under any other tap name")
    expect(Engine.isOwnCask("CubWatson/TrueMacUpdater/TrueMacUpdater"), "case does not matter")
    expect(!Engine.isOwnCask("truemacupdater-beta"), "a different cask with a similar name is not")
    expect(!Engine.isOwnCask("zed"), "other casks are not")
    expect(!Engine.isOwnCask(""), "an empty name is not")
}

section("Settings round-trip") {
    var settings = Settings()
    settings.ignored = ["formula:node"]
    settings.runningApps = .skip
    let data = try JSONEncoder().encode(settings)
    let decoded = try JSONDecoder().decode(Settings.self, from: data)
    expect(decoded == settings, "settings survive encoding")
    // A settings file from an older version, missing newer keys, still loads.
    let partial = try JSONDecoder().decode(Settings.self, from: Data(#"{"ignored":["a"]}"#.utf8))
    expect(partial.ignored == ["a"] && partial.runningApps == .quitAndReopen, "missing keys fall back to defaults")

    let verified = UpdateItem(id: "app:a", name: "A", source: .application, installedVersion: "1", availableVersion: "2", method: .brewAdopt(token: "a"))
    var byName = verified
    byName.id = "app:b"; byName.confidence = .nameOnly
    let ignored = UpdateItem(id: "formula:node", name: "node", source: .homebrew, installedVersion: "1", availableVersion: "2", method: .brewFormula(name: "node"))
    let result = CheckResult(date: Date(), updates: [verified, byName, ignored], apps: [], issues: [], checkedCounts: [:])
    expect(result.offered(settings).map(\.id) == ["app:a"], "ignored and name-only items are held back")
    expect(Set(result.heldBack(settings).map(\.id)) == ["app:b", "formula:node"], "held-back items are still reported")
    settings.includeNameOnlyMatches = true
    expect(result.offered(settings).map(\.id) == ["app:a", "app:b"], "opting in offers name-only matches")
}

// MARK: - Installing straight from the catalog

let directCatalogJSON = """
[
 {"token":"plain","name":["Plain"],"version":"2.0,77","homepage":"https://plain.example/","url":"https://plain.example/Plain-2.0.zip",
  "sha256":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","url_specs":{},"container":null,"depends_on":{"macos":{">=":["12"]}},
  "artifacts":[{"uninstall":[{"quit":"example.plain.app"}]},{"app":["Plain.app"]},{"binary":["$APPDIR/Plain.app/Contents/MacOS/cli"]},{"zap":[{"trash":["~/Library/Preferences/example.plain.app.plist"]}]}]},
 {"token":"unhashed","name":["Unhashed"],"version":"3.1","homepage":"https://unhashed.example/","url":"https://unhashed.example/U.dmg",
  "sha256":"no_check","artifacts":[{"app":["Unhashed.app"]}]},
 {"token":"packaged","name":["Packaged"],"version":"7.2.5","homepage":"https://packaged.example/","url":"https://packaged.example/P.pkg",
  "sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
  "artifacts":[{"uninstall":[{"pkgutil":"us.packaged.pkg","signal":["KILL","us.packaged.xos"]}]},{"pkg":["P.pkg"]}]},
 {"token":"scripted","name":["Scripted"],"version":"1.0","url":"https://scripted.example/S.zip","sha256":"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
  "artifacts":[{"app":["Scripted.app"]},{"postflight_steps":[{"steps":[]}]}]},
 {"token":"headers","name":["Headers"],"version":"1.0","url":"https://headers.example/H.zip","sha256":"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd",
  "url_specs":{"user_agent":"fake"},"artifacts":[{"app":["Headers.app"]}]},
 {"token":"nested","name":["Nested"],"version":"1.0","url":"https://nested.example/N.zip","sha256":"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee",
  "container":{"nested":"Inner.dmg"},"artifacts":[{"app":["Nested.app"]}]},
 {"token":"needy","name":["Needy"],"version":"1.0","url":"https://needy.example/N.zip","sha256":"ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
  "depends_on":{"cask":["plain"]},"artifacts":[{"app":["Needy.app"]}]},
 {"token":"pair","name":["Pair"],"version":"1.0","url":"https://pair.example/P.zip","sha256":"1111111111111111111111111111111111111111111111111111111111111111",
  "artifacts":[{"app":["One.app"]},{"app":["Two.app"]}]},
 {"token":"insecure","name":["Insecure"],"version":"1.0","url":"http://insecure.example/I.zip","sha256":"2222222222222222222222222222222222222222222222222222222222222222",
  "artifacts":[{"app":["Insecure.app"]}]},
 {"token":"future","name":["Future"],"version":"9.0","url":"https://future.example/F.zip","sha256":"3333333333333333333333333333333333333333333333333333333333333333",
  "depends_on":{"macos":{">=":["999"]}},"artifacts":[{"app":["Future.app"]}]},
 {"token":"twin-a","name":["Twin A"],"version":"1.0","url":"https://twin.example/a.zip","artifacts":[{"app":["Twin A.app"]},{"zap":[{"trash":["~/Library/Preferences/example.shared.id.plist"]}]}]},
 {"token":"twin-b","name":["Twin B"],"version":"1.0","url":"https://twin.example/b.zip","artifacts":[{"app":["Twin B.app"]},{"zap":[{"trash":["~/Library/Preferences/example.shared.id.plist"]}]}]}
]
"""

section("Installing straight from the catalog") {
    let catalog = try CaskCatalog.parse(Data(directCatalogJSON.utf8))
    let plain = catalog.cask("plain")!
    expect(plain.isSingleApp, "one app in a plain archive can be installed directly (extra binary links don't matter)")
    expect(plain.directDownload?.url.absoluteString == "https://plain.example/Plain-2.0.zip", "the direct download uses the cask's address")
    expect(plain.directDownload?.sha256 == String(repeating: "a", count: 64), "the checksum is carried, lower-cased")
    expect(plain.directDownload?.version == "2.0", "the visible part of the version is used")
    expect(plain.directDownload?.origin == .cask(token: "plain"), "the download remembers where it came from")

    let unhashed = catalog.cask("unhashed")!
    expect(unhashed.sha256 == nil, "no_check means there is no checksum")
    expect(unhashed.directDownload != nil, "a cask without a checksum is still installable (the developer check covers it)")

    for token in ["packaged", "scripted", "headers", "nested", "needy", "pair"] {
        expect(catalog.cask(token)?.isSingleApp == false, "\(token) needs Homebrew, so it is not installed directly")
        expect(catalog.cask(token)?.directDownload == nil, "\(token) has no direct download")
    }
    expect(catalog.cask("insecure")?.directDownload == nil, "a download that isn't HTTPS is never installed directly")
    expect(catalog.cask("future")?.supportsThisMac == false, "a cask that needs a newer macOS doesn't support this Mac")
    expect(catalog.cask("future")?.directDownload == nil, "…and is not offered as a direct download")

    // macOS and processor requirements.
    expect(CaskCatalog.meetsRequirements(["macos": [">=": ["13"]]], system: "15.2", isArm: true), ">= an older macOS is met")
    expect(!CaskCatalog.meetsRequirements(["macos": [">=": ["26"]]], system: "15.2", isArm: true), ">= a newer macOS is not met")
    expect(CaskCatalog.meetsRequirements(["macos": [">=": ["10.15"]]], system: "10.15", isArm: false), "an old dotted version compares correctly")
    expect(CaskCatalog.meetsRequirements(["macos": ["==": ["14", "15"]]], system: "15.2", isArm: true), "== lists every allowed major version")
    expect(!CaskCatalog.meetsRequirements(["macos": ["==": ["13", "14"]]], system: "15.2", isArm: true), "== rejects a version not listed")
    expect(!CaskCatalog.meetsRequirements(["arch": [["type": "intel", "bits": 64]]], system: "15.2", isArm: true), "an Intel-only cask is rejected on Apple silicon")
    expect(CaskCatalog.meetsRequirements(["arch": [["type": "arm", "bits": 64]]], system: "15.2", isArm: true), "an Apple-silicon cask is accepted on Apple silicon")
    expect(CaskCatalog.meetsRequirements([:], system: "15.2", isArm: true), "no requirements means supported")

    // Matching by bundle identifier when no cask installs a file of this name.
    let renamed = catalog.match(app("Plain 2.app", id: "example.plain.app", version: "1.0"))
    expect(renamed?.cask.token == "plain", "a renamed bundle is found by its bundle identifier")
    expect(renamed?.confidence == .verified, "…and the identifier makes it a verified match")
    let packaged = catalog.match(app("packaged.us.app", id: "us.packaged.xos", version: "7.0"))
    expect(packaged?.cask.token == "packaged", "an app that arrives in an installer package is found by identifier")
    expect(catalog.match(app("Shared.app", id: "example.shared.id", version: "1.0")) == nil, "an identifier two casks name is not a match")
    expect(catalog.match(app("Other.app", id: "example.plain", version: "1.0")) == nil, "a prefix of an identifier is not a match")
    expect(catalog.match(app("NoID.app", id: nil, version: "1.0")) == nil, "an app without an identifier can't be matched by one")

    // An identifier in a cask's rules is not proof by itself: rules also list helpers and sibling apps.
    let siblings = try CaskCatalog.parse(Data("""
    [{"token":"adobe-acrobat-pro","name":["Adobe Acrobat Pro DC"],"version":"26.1","url":"https://example.com/a.dmg",
      "artifacts":[{"pkg":["Acrobat.pkg"]},{"uninstall":[{"quit":["com.adobe.Acrobat.Pro","com.adobe.distiller"],"delete":"/Applications/Adobe Acrobat DC"}]}]},
     {"token":"logitech-options","name":["Logitech Options"],"version":"10.26","url":"https://example.com/l.zip",
      "artifacts":[{"pkg":["Options.pkg"]},{"uninstall":[{"launchctl":["com.logi.bolt.app"]}]}]},
     {"token":"zoom","name":["Zoom"],"version":"7.2.5","url":"https://example.com/z.pkg",
      "artifacts":[{"pkg":["zoom.pkg"]},{"uninstall":[{"signal":["KILL","us.zoom.xos"],"delete":["/Applications/zoom.us.app"]}]}]},
     {"token":"firefox","name":["Mozilla Firefox"],"version":"161.0","url":"https://example.com/en-US/Firefox.dmg","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      "languages":["de","en-GB","fr"],"artifacts":[{"app":["Firefox.app"]}]}]
    """.utf8))
    expect(siblings.match(app("Acrobat Distiller.app", id: "com.adobe.distiller", version: "25.0")) == nil,
           "a sibling app named in another product's rules is not that product")
    expect(siblings.match(app("Logi Bolt.app", id: "com.logi.bolt.app", version: "1.0")) == nil,
           "a launch agent's identifier does not tie an unrelated app to the cask")
    expect(siblings.match(app("zoom.us.app", id: "us.zoom.xos", version: "7.0"))?.cask.token == "zoom",
           "rules that remove this very app file do tie it to the cask")
    expect(siblings.match(app("Safari.app", id: "com.apple.safari", version: "27")) == nil, "Apple's identifiers are never matched this way")
    expect(siblings.cask("firefox")?.isSingleApp == false && siblings.cask("firefox")?.directDownload == nil,
           "a cask with per-language downloads is left to Homebrew: its listed file is only the default language")

    // What Homebrew itself says it installed (covers other taps, and a catalog that didn't load).
    let brewInfo = """
    Warning: something on the first line
    {"formulae":[],"casks":[
     {"token":"zed","full_token":"zed","artifacts":[{"uninstall":[{"quit":"dev.zed.Zed"}]},{"app":["Zed.app"]},{"zap":[{"trash":["~/x"]}]}]},
     {"token":"grammarly-desktop","artifacts":[{"app":["Grammarly Installer.app",{"target":"Grammarly Desktop.app"}]}]},
     {"token":"font-thing","artifacts":[{"font":["Thing.ttf"]}]}]}
    """
    let brewApps = Homebrew.parseInstalledCaskApps(brewInfo)
    expect(brewApps["zed"] == ["Zed.app"], "an installed cask's app is read from Homebrew's own answer")
    expect(brewApps["grammarly-desktop"] == ["Grammarly Desktop.app"], "…with a rename honoured")
    expect(brewApps["font-thing"] == [], "a cask without an app has none")
    expect(Homebrew.parseInstalledCaskApps("not json").isEmpty, "garbage gives nothing")
    expect(CaskCatalog.containsIdentifier("com.acme.foo", in: "~/library/preferences/com.acme.foo.plist", exactly: true), "exact: a preferences file names the identifier")
    expect(CaskCatalog.containsIdentifier("com.acme.foo", in: "~/library/saved application state/com.acme.foo.savedstate", exactly: true), "exact: a saved-state folder names it")
    expect(!CaskCatalog.containsIdentifier("com.acme.foo", in: "~/library/preferences/com.acme.foo.helper.plist", exactly: true), "exact: a longer dotted identifier is someone else")
    expect(CaskCatalog.containsIdentifier("com.acme.foo", in: "com.acme.foo", exactly: true), "exact: the bare identifier matches")
}

// MARK: - Electron update feeds

section("Electron update feeds") {
    func manifest(_ yaml: String) -> String? { ElectronFeed.manifestURL(fromConfiguration: yaml)?.absoluteString }

    expect(manifest("provider: s3\nbucket: my-artifacts\npath: latest/mac-arm64\nupdaterCacheDirName: x-updater\n")
           == "https://my-artifacts.s3.amazonaws.com/latest/mac-arm64/latest-mac.yml", "an S3 bucket with a path")
    expect(manifest("provider: s3\nbucket: my.dotted.bucket\nregion: us-east-1\n")
           == "https://s3.amazonaws.com/my.dotted.bucket/latest-mac.yml", "a dotted bucket in us-east-1")
    expect(manifest("provider: s3\nbucket: my.dotted.bucket\nregion: eu-west-1\npath: /mac\n")
           == "https://s3-eu-west-1.amazonaws.com/my.dotted.bucket/mac/latest-mac.yml", "a dotted bucket in another region")
    expect(manifest("provider: s3\nbucket: my.dotted.bucket\n") == nil, "a dotted bucket without a region can't be addressed")
    expect(manifest("provider: s3\nbucket: b\nendpoint: https://minio.example.com/\n")
           == "https://minio.example.com/b/latest-mac.yml", "a custom S3 endpoint")
    expect(manifest("provider: generic\nurl: 'https://updates.example.com/app/'\nchannel: beta\n")
           == "https://updates.example.com/app/beta-mac.yml", "a generic server, with a channel and quotes")
    expect(manifest("provider: generic\nurl: http://updates.example.com/app\n") == nil, "a feed that isn't HTTPS is not used")
    expect(manifest("provider: spaces\nname: space\nregion: nyc3\npath: releases\n")
           == "https://space.nyc3.digitaloceanspaces.com/releases/latest-mac.yml", "a DigitalOcean space")
    expect(manifest("provider: github\nowner: acme\nrepo: widget\n")
           == "https://github.com/acme/widget/releases/latest/download/latest-mac.yml", "a GitHub repository")
    expect(manifest("provider: github\nowner: acme\nrepo: widget\nprivate: true\n") == nil, "a private repository can't be read")
    expect(manifest("provider: keygen\naccount: x\n") == nil, "a provider that needs an account is not guessed at")
    expect(manifest("nothing useful") == nil, "a file without a provider gives nothing")

    let yaml = """
    version: 5.0.0
    files:
      - url: guardian-browser-arm64.zip
        sha512: QUJDRA==
        size: 123456789
      - url: guardian-browser-arm64.dmg
        sha512: RUZHSA==
        size: 123456999
      - url: Guardian Browser-5.0.0.zip
        sha512: SUpLTA==
        size: 1
    path: guardian-browser-arm64.zip
    sha512: QUJDRA==
    releaseDate: '2026-11-01T10:00:00.000Z'
    """
    let parsed = ElectronFeed.parseManifest(yaml)
    expect(parsed?.version == "5.0.0", "the version is read")
    expect(parsed?.files.count == 3, "every file is read (got \(parsed?.files.count ?? 0))")
    expect(parsed?.files.first?.sha512 == "QUJDRA==", "each file keeps its own checksum")
    expect(ElectronFeed.pickFile(parsed?.files ?? [], isArm: true)?.url == "guardian-browser-arm64.zip", "Apple silicon takes the arm64 zip")
    expect(ElectronFeed.pickFile(parsed?.files ?? [], isArm: false)?.url == "Guardian Browser-5.0.0.zip", "Intel takes the file without arm64 in its name")

    let legacy = ElectronFeed.parseManifest("version: 1.2.3\npath: App-1.2.3-mac.zip\nsha512: QUJDRA==\n")
    expect(legacy?.files.first?.url == "App-1.2.3-mac.zip", "an old single-file manifest is understood")
    expect(ElectronFeed.parseManifest("files:\n  - url: a.zip\n") == nil, "a manifest without a version is rejected")
    expect(ElectronFeed.parseManifest("<html>Not found</html>") == nil, "a web page is not a manifest")

    let base = URL(string: "https://bucket.s3.amazonaws.com/latest/mac-arm64/latest-mac.yml")!
    expect(ElectronFeed.resolve("guardian-browser-arm64.zip", against: base)?.absoluteString
           == "https://bucket.s3.amazonaws.com/latest/mac-arm64/guardian-browser-arm64.zip", "a file name resolves next to the manifest")
    expect(ElectronFeed.resolve("Guardian Browser-5.0.0.zip", against: base)?.absoluteString
           == "https://bucket.s3.amazonaws.com/latest/mac-arm64/Guardian%20Browser-5.0.0.zip", "a file name with a space is encoded")
    expect(ElectronFeed.resolve("https://cdn.example.com/a.zip", against: base)?.host == "cdn.example.com", "a full address is used as it is")

    let old = app("Guardian Browser.app", id: "com.example.guardian", version: "4.9.0")
    func verdict(_ manifest: ElectronFeed.Manifest, _ subject: InstalledApp) throws -> Finding {
        try ElectronFeed.finding(in: manifest, for: subject, manifestURL: base, darwinVersion: "24.6.0", isArm: true)
    }
    if let parsed {
        let found = try verdict(parsed, old)
        if case .update(let download) = found {
            expect(download.version == "5.0.0" && download.sha512 == "QUJDRA==" && download.origin == .electron, "an older copy gets the arm64 zip with its checksum")
        } else {
            expect(false, "an older copy should be offered an update")
        }
        let current = try verdict(parsed, app("Guardian Browser.app", id: "com.example.guardian", version: "5.0.0"))
        expect(current == .current, "the same version is current")
        var needsNewer = parsed
        // electron-updater compares this with the kernel's version. macOS 15.6 is Darwin 24.6.
        needsNewer.minimumSystemVersion = "24.0.0"
        let onSequoia = try verdict(needsNewer, old)
        expect(onSequoia != .current, "the minimum system is a Darwin version, so macOS 15 meets 24.0.0")
        needsNewer.minimumSystemVersion = "25.0.0"
        let tooNew = try verdict(needsNewer, old)
        expect(tooNew == .current, "an update this macOS can't run is not offered")
    }
    if let packageOnly = ElectronFeed.parseManifest("version: 6.0.0\nfiles:\n  - url: App-6.0.0.pkg\n    sha512: QUJDRA==\n") {
        let found = try verdict(packageOnly, old)
        if case .notice(let version, let page) = found {
            expect(version == "6.0.0" && page.lastPathComponent == "App-6.0.0.pkg" && page.isSecureWeb, "a newer version that only comes as a package is a notice with a secure link")
        } else {
            expect(false, "a package-only update should be a notice, not silence")
        }
    }
    // A version that can't be compared is "couldn't tell", never "up to date".
    if let odd = ElectronFeed.parseManifest("version: nightly\nfiles:\n  - url: App.zip\n    sha512: QUJDRA==\n") {
        var threw = false
        do { _ = try verdict(odd, old) } catch { threw = true }
        expect(threw, "a feed version with no number in it is an error, not 'up to date'")
    }

    // A hijacked feed can't point anyone at anything but an https address.
    for hostile in ["http://evil.example/Update.pkg", "smb://evil/share/Update.pkg", "file:///Users/Shared/Update.pkg", "evilscheme://run"] {
        expect(ElectronFeed.resolve(hostile, against: base) == nil, "\(hostile) is never used")
        if let poisoned = ElectronFeed.parseManifest("version: 9.9.9\nfiles:\n  - url: \(hostile)\n    sha512: QUJDRA==\n") {
            var threw = false
            do { _ = try verdict(poisoned, old) } catch { threw = true }
            expect(threw, "a newer version with only \(hostile) to offer is an error, not a link and not 'up to date'")
        }
    }
}

// MARK: - GitHub releases

section("Darwin version") {
    let darwin = ElectronFeed.currentDarwinVersion()
    expect(Version(darwin).isComparable && darwin.split(separator: ".").count == 3, "the kernel version is read (got \(darwin))")
}

section("GitHub releases") {
    expect(GitHubReleases.version(fromTag: "v1.3.18.6") == "1.3.18.6", "a leading v is dropped")
    expect(GitHubReleases.version(fromTag: "release-2.0") == "2.0", "leading words are dropped")
    expect(GitHubReleases.version(fromTag: "2.8.0") == "2.8.0", "a bare version is kept")
    expect(GitHubReleases.version(fromTag: "nightly") == "nightly", "a tag without a number is left alone")
    for (tag, version) in [("v1.2.3-mac", "1.2.3"), ("1.2.3-macOS-universal", "1.2.3"), ("v2.0.stable", "2.0"), ("4.1-release", "4.1"),
                           ("v3.0.0-beta.2", "3.0.0-beta.2"), ("2.0-rc1", "2.0-rc1"), ("1.25b", "1.25b"), ("v1.3-mac-beta", "1.3-mac-beta")] {
        expect(GitHubReleases.version(fromTag: tag) == version, "\(tag) is version \(version) (got \(GitHubReleases.version(fromTag: tag)))")
    }

    let tagged = GitHubReleases.release(fromFinalURL: URL(string: "https://github.com/aseprite/aseprite/releases/tag/v1.3.18.6")!, repository: "Aseprite/Aseprite")
    expect(tagged?.tag == "v1.3.18.6" && tagged?.version == "1.3.18.6", "the newest release is read from where GitHub sends the request")
    expect(tagged?.repository == "aseprite/aseprite", "the repository name GitHub answers with is the one kept")
    expect(GitHubReleases.release(fromFinalURL: URL(string: "https://github.com/aseprite/api/releases")!, repository: "aseprite/api") == nil,
           "a repository with no releases gives nothing")

    let html = """
    <a href="/rxhanson/Rectangle/releases/download/v0.90/Rectangle0.90.dmg" rel="nofollow">x</a>
    <a href="/rxhanson/Rectangle/releases/download/v0.90/Rectangle96-91.delta">y</a>
    <a href="/rxhanson/Rectangle/archive/refs/tags/v0.90.zip">source</a>
    <a href="/someone/else/releases/download/v1/Other.dmg">other</a>
    <a href="/rxhanson/Rectangle/releases/download/v0.90/Rectangle0.90.dmg">again</a>
    """
    let assets = GitHubReleases.assets(inHTML: html, repository: "RxHanson/rectangle")
    expect(assets.map(\.lastPathComponent) == ["Rectangle0.90.dmg", "Rectangle96-91.delta"],
           "only this repository's release files are listed, once each (got \(assets.map(\.lastPathComponent)))")

    func urls(_ names: [String]) -> [URL] { names.map { URL(string: "https://github.com/o/r/releases/download/v1/\($0)")! } }
    func pick(_ names: [String], name: String = "Widget", arm: Bool = true) -> String? {
        GitHubReleases.pickMacAsset(urls(names), appName: name, isArm: arm)?.lastPathComponent
    }
    expect(pick(["Widget-1.0.dmg"]) == "Widget-1.0.dmg", "a single disk image is the download")
    expect(pick(["Widget-arm64.dmg", "Widget-x64.dmg"]) == "Widget-arm64.dmg", "Apple silicon takes the arm64 file")
    expect(pick(["Widget-arm64.dmg", "Widget-x64.dmg"], arm: false) == "Widget-x64.dmg", "Intel takes the x64 file")
    expect(pick(["Widget-universal.zip", "Widget-x64.zip"]) == "Widget-universal.zip", "a universal file is used when there is no native one")
    expect(pick(["Widget-x64.dmg"]) == nil, "an Intel-only release is not installed on Apple silicon")
    expect(pick(["Widget.dmg", "Widget.zip"]) == "Widget.dmg", "a disk image is preferred to a zip of the same thing")
    expect(pick(["Widget-1.0.dmg", "Widget-1.0-setapp.dmg"]) == nil, "two candidates of the same kind are not guessed between")
    expect(pick(["Widget-win64.zip", "Widget-linux.zip", "Widget.dSYM.zip", "Widget.exe"]) == nil, "files for other systems are never picked")
    expect(pick(["cli-tool.zip", "Widget.zip"]) == "Widget.zip", "a file named after the app wins over one that isn't")
    expect(pick(["notes.txt", "Widget.pkg"]) == nil, "only disk images and zips are installable")
    expect(pick(["IntelliJ-2026.dmg"], name: "IntelliJ") == "IntelliJ-2026.dmg", "'intel' inside a longer word is not a processor mark")
    expect(pick(["Sourcetree_4.2.dmg"], name: "Sourcetree") == "Sourcetree_4.2.dmg", "'source' inside a longer word is not a source archive")
    expect(pick(["Widget-win-arm64.zip", "Widget-mac-universal.zip"]) == "Widget-mac-universal.zip", "a Windows file for arm64 is not the Mac download")
    expect(pick(["Widget-arm.zip", "Widget-intel.zip", "Widget.dmg"]) == "Widget-arm.zip", "a bare 'arm' marks the Apple-silicon file")
    expect(pick([]) == nil, "a release without files has no download")

    func candidates(_ file: String, _ id: String?, _ mentioned: [String] = []) -> [String] {
        GitHubReleases.candidates(for: app(file, id: id, version: "1.0"), mentioned: mentioned)
    }
    expect(candidates("Aseprite.app", "org.aseprite.Aseprite", ["aseprite/api"]) == ["aseprite/Aseprite"],
           "an owner the app links to, plus the app's name (the linked repository itself is not a candidate)")
    expect(candidates("Rectangle.app", "com.knollsoft.Rectangle", ["rxhanson/Rectangle"]).first == "rxhanson/Rectangle",
           "a repository named in the app, and named like the app, comes first")
    expect(candidates("AltTab.app", "com.lwouis.alt-tab-macos", ["lwouis/alt-tab-macos"]).contains("lwouis/alt-tab-macos"), "the last part of the bundle id counts as the app's name")
    expect(candidates("Tool.app", "io.github.someone.Tool", ["someone/other"]) == ["someone/Tool"], "io.github bundle ids name the owner third")
    expect(candidates("My App.app", "com.acme.myapp", ["acme/docs"]).contains("acme/My-App"), "a space in the name is tried as a hyphen")
    expect(candidates("Thing.app", nil).isEmpty, "no mention means no candidates")
    expect(candidates("SecretTool.app", "com.acme.SecretTool").isEmpty,
           "the vendor in a bundle id is never guessed at: an account of that name could be anyone's, and asking would reveal a private app's name")
    expect(candidates("Thing.app", "com.acme.Thing", ["lib/sqlite"]) == ["lib/Thing"], "only owners the app itself links to are considered")
    expect(GitHubReleases.release(fromFinalURL: URL(string: "https://evil.example/aseprite/aseprite/releases/tag/v9")!, repository: "aseprite/aseprite") == nil,
           "a release page that isn't on github.com is not believed (a tampered cache can't redirect it)")
    expect(GitHubReleases.release(fromFinalURL: URL(string: "http://github.com/aseprite/aseprite/releases/tag/v9")!, repository: "aseprite/aseprite") == nil,
           "…nor one that isn't https")
}

// MARK: - Addresses inside an app

section("Finding update addresses inside an app") {
    var binary = Data([0x00, 0xCF, 0xFA, 0xED, 0xFE, 0x00])
    binary.append(Data("https://softwareupdate.example.com/update/thing/appcast.xml".utf8))
    binary.append(Data([0x00, 0x00]))
    binary.append(Data("See https://github.com/acme/Thing.git for source, or https://github.com/acme/Thing/issues.".utf8))
    binary.append(Data([0x00]))
    binary.append(Data("https://softwareupdate.example.com/update/thing/appcast.xml".utf8))   // second architecture
    binary.append(Data([0x00, 0xFF]))
    binary.append(Data("http://insecure.example.com/appcast.xml".utf8))
    binary.append(Data([0x00]))
    binary.append(Data("appcast without an address".utf8))
    binary.append(Data([0x00]))

    let feeds = FeedDiscovery.appcastURLs(in: binary)
    expect(feeds.map(\.absoluteString) == ["https://softwareupdate.example.com/update/thing/appcast.xml"],
           "exactly the one secure appcast address is found, once (got \(feeds.map(\.absoluteString)))")
    expect(FeedDiscovery.gitHubRepositories(in: binary) == ["acme/Thing"], "GitHub repositories are read from addresses, without .git, once each")

    var two = binary
    two.append(Data("https://other.example.com/beta/appcast.xml".utf8))
    two.append(Data([0x00]))
    expect(FeedDiscovery.appcastURLs(in: two).count == 2, "two different appcast addresses are both reported (the caller refuses to choose)")
    expect(FeedDiscovery.appcastURLs(in: Data("no addresses here".utf8)).isEmpty, "a file without addresses gives nothing")
    expect(FeedDiscovery.urls(in: Data("(https://example.com/appcast.xml).".utf8), containing: "appcast").first?.absoluteString
           == "https://example.com/appcast.xml", "surrounding punctuation is not part of the address")

    // A discovered feed is only ever used together with the app's own public key.
    let keyless = app("Thing.app", id: "com.acme.thing", version: "1.0")
    expect(FeedDiscovery.sparkleFeed(for: keyless) == nil, "an app without a Sparkle public key gets no discovered feed")
    let declared = app("Thing.app", id: "com.acme.thing", version: "1.0", feed: "https://a.example/appcast.xml", key: "abc")
    expect(FeedDiscovery.sparkleFeed(for: declared) == nil, "an app that declares its feed is not searched")
}

// MARK: - Installomator

let installomatorScript = """
#!/bin/zsh
downloadURLFromGit() { echo unused; }
case $1 in
ignored) ;;
esac
# MARK: labels in case statement
case $label in
longversion)
    printlog "version"
    exit 0
    ;;
valuesfromarguments)
    ;;

# label descriptions start here
rectangle)
    name="Rectangle"
    type="dmg"
    downloadURL=$(downloadURLFromGit rxhanson Rectangle)
    appNewVersion=$(versionFromGit rxhanson Rectangle)
    expectedTeamID="XSYZ3E4B7D"
    ;;
zed)
    name="Zed"
    type="dmg"
    if [[ $(arch) == "arm64" ]]; then
        archiveName="Zed-aarch64.dmg"
    elif [[ $(arch) == "i386" ]]; then
        archiveName="Zed-x86_64.dmg"
    fi
    downloadURL="$(downloadURLFromGit zed-industries zed)"
    appNewVersion="$(versionFromGit zed-industries zed)"
    expectedTeamID="MQ55VZLNZQ"
    ;;
iterm2)
    name="iTerm"
    type="zip"
    downloadURL="https://iterm2.com/downloads/stable/latest"
    appNewVersion=$(curl -is https://iterm2.com/downloads/stable/latest | grep location: | cut -d "-" -f 2)
    expectedTeamID="H7V7XYVQ7D"
    blockingProcesses=( "iTerm" "iTerm2" )
    ;;
fixedthing)
    name="Fixed Thing"
    type="zip"
    appNewVersion="4.2"
    downloadURL="https://fixed.example.com/FixedThing-${appNewVersion}.zip" # pinned
    expectedTeamID="ABCDE12345"
    ;;
packagedthing|packagedalias)
    name="Packaged Thing"
    appName="PackagedThing.app"
    type="pkg"
    downloadURL=$(downloadURLFromGit acme packaged)
    appNewVersion=$(versionFromGit acme packaged)
    expectedTeamID="PKGTEAM123"
    ;;
conditional)
    name="Conditional"
    type="dmg"
    if [[ $(sw_vers -productVersion | cut -d. -f1) -ge 14 ]]; then
        downloadURL="https://conditional.example.com/new.dmg"
    else
        downloadURL="https://conditional.example.com/old.dmg"
    fi
    appNewVersion=$(versionFromGit acme conditional)
    expectedTeamID="CONDTEAM12"
    ;;
nestedcase)
    name="Nested"
    type="dmg"
    case $(arch) in
        arm64)
            archiveName="Nested-arm.dmg"
            ;;
        *)
            archiveName="Nested-intel.dmg"
            ;;
    esac
    downloadURL=$(downloadURLFromGit acme nested)
    appNewVersion=$(versionFromGit acme nested)
    expectedTeamID="NESTTEAM12"
    ;;
insecure)
    name="Insecure"
    type="zip"
    downloadURL="http://insecure.example.com/I.zip"
    appNewVersion="1.0"
    expectedTeamID="INSECURE12"
    ;;
noteam)
    name="No Team"
    type="dmg"
    downloadURL=$(downloadURLFromGit acme noteam)
    appNewVersion=$(versionFromGit acme noteam)
    ;;
rectanglebeta)
    name="Rectangle"
    type="dmg"
    downloadURL=$(downloadURLFromGit rxhanson Rectangle-Beta)
    appNewVersion=$(versionFromGit rxhanson Rectangle-Beta)
    expectedTeamID="XSYZ3E4B7D"
    ;;
*)
    cleanupAndExit 1 "unknown label"
    ;;
esac

# MARK: after the labels
name="not a label"
"""

section("Installomator labels") {
    let arm = InstallomatorCatalog.parse(installomatorScript, isArm: true)
    let intel = InstallomatorCatalog.parse(installomatorScript, isArm: false)
    func label(_ key: String, _ list: [InstallomatorCatalog.Label] = arm) -> InstallomatorCatalog.Label? { list.first { $0.key == key } }

    expect(label("longversion") == nil && label("valuesfromarguments") == nil, "the script's own cases are not labels")
    expect(label("noteam") == nil, "a label without a developer team is dropped")
    expect(label("ignored") == nil, "an earlier case statement in the script is not read as labels")

    let rectangle = label("rectangle")
    expect(rectangle?.appName == "Rectangle" && rectangle?.type == "dmg" && rectangle?.teamID == "XSYZ3E4B7D", "name, type and team are read")
    expect(rectangle?.url == .github(owner: "rxhanson", repository: "Rectangle"), "downloadURLFromGit is understood")
    expect(rectangle?.version == .github(owner: "rxhanson", repository: "Rectangle"), "versionFromGit is understood")
    expect(rectangle?.isInstallable == true && rectangle?.isCheckable == true, "a GitHub disk image is installable and checkable")

    expect(label("zed")?.archiveName == "Zed-aarch64.dmg", "the Apple-silicon branch is taken on Apple silicon")
    expect(label("zed", intel)?.archiveName == "Zed-x86_64.dmg", "the Intel branch is taken on Intel")
    expect(label("zed")?.url == .github(owner: "zed-industries", repository: "zed"), "a quoted helper call is understood")

    let iterm = label("iterm2")
    expect(iterm?.url == .literal("https://iterm2.com/downloads/stable/latest"), "a fixed address is kept")
    expect(iterm?.version == nil && iterm?.isCheckable == false, "a version worked out by running a command is unknown, never run")

    let fixed = label("fixedthing")
    expect(fixed?.url == .literal("https://fixed.example.com/FixedThing-4.2.zip"), "a variable holding plain text is substituted; a trailing comment is ignored")
    expect(fixed?.version == .literal("4.2"), "a fixed version is kept")

    let packaged = label("packagedthing")
    expect(packaged?.appName == "PackagedThing", "appName overrides name, without .app")
    expect(packaged?.isInstallable == false && packaged?.isCheckable == true, "a package can be checked but not installed")
    expect(label("packagedalias") == nil, "a label with two names is listed once, under the first")

    expect(label("conditional")?.url == nil, "an address set under a condition that can't be decided is unknown")
    expect(label("nestedcase")?.url == nil, "a file-name pattern set inside a nested case makes the GitHub download unknown")
    expect(label("nestedcase")?.archiveName == nil, "…and the pattern itself is not guessed")
    expect(label("insecure")?.url == nil, "an address that isn't HTTPS is dropped")
    expect(!arm.contains { $0.appName == "not a label" }, "text after the labels is not read")

    let catalog = InstallomatorCatalog(labels: arm)
    expect(catalog.match(app("Zed.app", id: "dev.zed.Zed", version: "1.0", team: "MQ55VZLNZQ"))?.key == "zed", "same name and same team match")
    expect(catalog.match(app("Zed.app", id: "dev.zed.Zed", version: "1.0", team: "SOMEONEELS")) == nil, "the same name from another developer does not match")
    expect(catalog.match(app("Zed.app", id: "dev.zed.Zed", version: "1.0")) == nil, "an app with no developer team never matches")
    expect(catalog.match(app("fixed-thing.app", id: "x.y", version: "1.0", team: "ABCDE12345"))?.key == "fixedthing", "names are compared without case, spaces or punctuation")
    expect(catalog.match(app("iTerm.app", id: "x.y", version: "1.0", team: "H7V7XYVQ7D")) == nil, "a label that can't say the latest version is not a match")
    expect(catalog.match(app("Rectangle.app", id: "x.y", version: "1.0", team: "XSYZ3E4B7D"))?.key == "rectangle",
           "of two different labels for one name, the one named exactly like the app is used")

    func urls(_ names: [String]) -> [URL] { names.map { URL(string: "https://github.com/o/r/releases/download/v1/\($0)")! } }
    let files = urls(["Zed-x86_64.dmg", "Zed-aarch64.dmg", "Zed.zip"])
    expect(InstallomatorCatalog.pickAsset(files, label: label("zed")!)?.lastPathComponent == "Zed-aarch64.dmg", "the file-name pattern picks the file")
    expect(InstallomatorCatalog.pickAsset(urls(["notes.txt", "Rectangle2.0.5.dmg", "Rectangle.zip"]), label: rectangle!)?.lastPathComponent == "Rectangle2.0.5.dmg",
           "without a pattern, the one file of the label's type")
    #if arch(arm64)
    expect(InstallomatorCatalog.pickAsset(files, label: rectangle!)?.lastPathComponent == "Zed-aarch64.dmg",
           "several files of the type and no pattern: the one for this Mac's processor, not the first listed")
    #endif
    expect(InstallomatorCatalog.pickAsset(urls(["A-1.dmg", "B-1.dmg"]), label: rectangle!) == nil, "several files that can't be told apart are not guessed between")
    expect(InstallomatorCatalog.pickAsset(urls(["notes.txt"]), label: rectangle!) == nil, "no file of the right type means no download")

    // Labels that compare something other than the visible version can't be checked.
    let special = InstallomatorCatalog.parse("""
    case $label in
    custom)
        name="Custom"
        type="dmg"
        appCustomVersion(){ /usr/bin/defaults read /Applications/Custom.app/Contents/Info.plist build }
        downloadURL=$(downloadURLFromGit acme custom)
        appNewVersion=$(versionFromGit acme custom)
        expectedTeamID="CUSTOMTEAM"
        ;;
    bybuild)
        name="By Build"
        type="dmg"
        versionKey="CFBundleVersion"
        downloadURL=$(downloadURLFromGit acme bybuild)
        appNewVersion=$(versionFromGit acme bybuild)
        expectedTeamID="BUILDTEAM1"
        ;;
    escaped)
        name="Escaped"
        type="dmg"
        archiveName="Escaped-mac-arm64\\\\.dmg"
        downloadURL=$(downloadURLFromGit acme escaped)
        appNewVersion=$(versionFromGit acme escaped)
        expectedTeamID="ESCAPETEAM"
        ;;
    privileges)
        name="Privileges"
        type="zip"
        appNewVersion="1.5.4"
        downloadURL="https://example.com/Privileges-1.5.4.zip"
        expectedTeamID="7R5ZEU67FQ"
        ;;
    privileges2)
        name="Privileges"
        type="pkg"
        downloadURL=$(downloadURLFromGit SAP macOS-enterprise-privileges)
        appNewVersion=$(versionFromGit SAP macOS-enterprise-privileges)
        expectedTeamID="7R5ZEU67FQ"
        ;;
    esac
    """, isArm: true)
    func extra(_ key: String) -> InstallomatorCatalog.Label? { special.first { $0.key == key } }
    expect(extra("custom")?.isCheckable == false, "a label with its own way of reading the version can't be checked")
    expect(extra("bybuild")?.isCheckable == false, "a label that compares the build number can't be checked against the visible version")
    expect(extra("escaped")?.archiveName == "Escaped-mac-arm64\\.dmg", "a doubled backslash inside double quotes is one backslash (got \(extra("escaped")?.archiveName ?? "nil"))")
    expect(InstallomatorCatalog.pickAsset(urls(["Escaped-mac-x64.dmg", "Escaped-mac-arm64.dmg"]), label: extra("escaped")!)?.lastPathComponent == "Escaped-mac-arm64.dmg",
           "…so the pattern matches the real file name")
    expect(InstallomatorCatalog(labels: special).match(app("Privileges.app", id: "corp.sap.privileges", version: "2.1", team: "7R5ZEU67FQ"))?.key == "privileges2",
           "when a pinned label and a live one both fit, the live one is used (a pinned version would say 'up to date' forever)")
}

// MARK: - App Store lookup

section("App Store lookup parsing") {
    let json = """
    {"resultCount":5,"results":[
     {"kind":"mac-software","bundleId":"com.microsoft.Word","version":"16.115.3","trackId":462054704,"minimumOsVersion":"15.0"},
     {"kind":"software","bundleId":"com.apple.Pages","version":"16.0","trackId":361309726,"minimumOsVersion":"26.0"},
     {"kind":"software","bundleId":"com.example.both","version":"3.0","trackId":10,"minimumOsVersion":"18.0"},
     {"kind":"mac-software","bundleId":"com.example.both","version":"3.1","trackId":"11","minimumOsVersion":"13.0"},
     {"kind":"ebook","bundleId":"com.example.book","version":"1.0","trackId":12}]}
    """
    let entries = AppStoreLookup.parse(Data(json.utf8))
    expect(entries.map(\.bundleID) == ["com.microsoft.Word", "com.apple.Pages", "com.example.both"], "one entry per app, other kinds dropped (got \(entries.map(\.bundleID)))")
    expect(entries[0].appID == "462054704" && entries[0].version == "16.115.3" && entries[0].minimumSystem == "15.0", "id, version and minimum macOS are read")
    expect(entries[1].version == "16.0" && entries[1].minimumSystem == nil, "an app sold for Mac and iPhone together is kept, without the iPhone's minimum system")
    expect(entries[2].version == "3.1" && entries[2].appID == "11", "when a Mac listing and a combined listing both exist, the Mac one wins")
    expect(AppStoreLookup.parse(Data("not json".utf8)).isEmpty, "garbage gives nothing")
    expect(AppStoreLookup.storePage(appID: "462054704").absoluteString == "macappstore://apps.apple.com/app/id462054704", "the App Store page of one app")
}

// MARK: - What the scanner reads

section("Reading an app bundle") {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmu-scan-test-\(UUID().uuidString)")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    func bundle(_ name: String, _ plist: [String: Any], files: [String] = []) throws -> String {
        let url = root.appendingPathComponent(name)
        try fm.createDirectory(at: url.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        var info = plist
        info["CFBundleExecutable"] = info["CFBundleExecutable"] ?? "main"
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: url.appendingPathComponent("Contents/Info.plist"))
        for file in files {
            let target = url.appendingPathComponent("Contents/\(file)")
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: target)
        }
        return url.path
    }

    let plain = try bundle("Plain.app", ["CFBundleIdentifier": "com.acme.plain", "CFBundleShortVersionString": "1.0"], files: ["MacOS/main"])
    let read = InstalledApp.read(at: plain)
    expect(read?.externalExecutable == nil, "an ordinary app is not a launcher")
    expect(read?.updater == nil && read?.hasBuiltInUpdater == false, "an app with no updater is seen as having none")
    expect(read?.teamID == nil, "an unsigned bundle has no developer team")
    expect(read?.executablePath?.hasSuffix("Contents/MacOS/main") == true, "the main executable is located")
    expect(read?.isSystemApp == false, "an app in an ordinary folder is not part of macOS")

    // A launcher: its executable is a link to a program outside the bundle.
    let tool = root.appendingPathComponent("bin/claude")
    try fm.createDirectory(at: tool.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("x".utf8).write(to: tool)
    let launcher = try bundle("Handler.app", ["CFBundleIdentifier": "com.acme.handler", "CFBundleVersion": "1.0"])
    try fm.createSymbolicLink(atPath: launcher + "/Contents/MacOS/main", withDestinationPath: tool.path)
    expect((InstalledApp.read(at: launcher)?.externalExecutable as NSString?)?.lastPathComponent == "claude", "a link to an outside program marks a launcher, named after the program")

    // A link that stays inside the bundle is not a launcher.
    let inner = try bundle("Inner.app", ["CFBundleIdentifier": "com.acme.inner", "CFBundleVersion": "1.0"], files: ["Frameworks/real"])
    try fm.createSymbolicLink(atPath: inner + "/Contents/MacOS/main", withDestinationPath: "../Frameworks/real")
    expect(InstalledApp.read(at: inner)?.externalExecutable == nil, "a link to a file inside the same bundle is not a launcher")

    let electron = try bundle("Electron.app", ["CFBundleIdentifier": "com.acme.electron", "CFBundleShortVersionString": "1.0"],
                              files: ["MacOS/main", "Resources/app-update.yml", "Frameworks/Squirrel.framework/x"])
    expect(InstalledApp.read(at: electron)?.electronUpdateFile?.hasSuffix("Resources/app-update.yml") == true, "electron-builder's update file is found")
    expect(InstalledApp.read(at: electron)?.updater == .electronBuilder, "an update file outranks the Squirrel framework beside it")

    let squirrel = try bundle("Squirrel.app", ["CFBundleIdentifier": "com.acme.squirrel"], files: ["MacOS/main", "Frameworks/Squirrel.framework/x"])
    expect(InstalledApp.read(at: squirrel)?.updater == .squirrel, "Squirrel is recognised")
    let staticSparkle = try bundle("Static.app", ["CFBundleIdentifier": "com.acme.static", "SUPublicEDKey": "abc", "SUDefaultsDomain": "com.acme.shared"], files: ["MacOS/main"])
    expect(InstalledApp.read(at: staticSparkle)?.updater == .sparkle, "Sparkle linked into the app is recognised by its Info.plist keys")
    expect(InstalledApp.read(at: staticSparkle)?.sparkleDefaultsDomain == "com.acme.shared", "SUDefaultsDomain names where Sparkle saves its settings")
    expect(InstalledApp.read(at: squirrel)?.sparkleDefaultsDomain == "com.acme.squirrel", "…otherwise it is the bundle id")
    let mozilla = try bundle("Fox.app", ["CFBundleIdentifier": "org.acme.fox"], files: ["MacOS/main", "MacOS/updater.app/Contents/Info.plist"])
    expect(InstalledApp.read(at: mozilla)?.updater == .mozilla, "Mozilla's updater is recognised")

    // Things another program keeps current.
    let chrome = try bundle("Docs.app", ["CFBundleIdentifier": "com.google.Chrome.app.abc", "CFBundleShortVersionString": "143.0",
                                         "CrAppModeShortcutID": "abc", "CrBundleIdentifier": "com.google.Chrome"], files: ["MacOS/main"])
    expect(InstalledApp.read(at: chrome)?.webAppBrowser == "Google Chrome", "a web app made by Chrome names its browser")
    expect(InstalledApp.browser(forWebApp: ["CrAppModeShortcutID": "x", "CrBundleIdentifier": "com.new.browser"], bundleID: nil) == "the browser that made it",
           "an unfamiliar browser's web app is still a web app")
    expect(InstalledApp.browser(forWebApp: [:], bundleID: "com.apple.Safari.WebApp.1B2C") == "Safari", "so is one made by Safari")
    expect(read?.webAppBrowser == nil && read?.managedBy == nil, "an ordinary app is neither")
    func at(_ path: String, _ id: String) -> InstalledApp { InstalledApp(path: path, name: "X", bundleID: id, version: "1") }
    expect(at("/Applications/Setapp/X.app", "com.acme.x").managedBy == "Setapp", "an app in Setapp's folder is Setapp's")
    expect(at("/Applications/X.app", "com.acme.x-setapp").managedBy == "Setapp", "so is a Setapp edition anywhere else")
    expect(at("/Applications/Setapp.app", "com.setapp.DesktopClient").managedBy == nil, "Setapp itself is not")

    // An iPhone or iPad app: no Contents folder, the real app inside a wrapper.
    let phone = root.appendingPathComponent("Phone.app/Wrapper/Inner.app")
    try fm.createDirectory(at: phone, withIntermediateDirectories: true)
    try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.acme.phone", "CFBundleShortVersionString": "3.2", "CFBundleVersion": "7"], format: .xml, options: 0)
        .write(to: phone.appendingPathComponent("Info.plist"))
    let sideloaded = InstalledApp.read(at: root.path + "/Phone.app")
    expect(sideloaded?.name == "Phone" && sideloaded?.version == "3.2" && sideloaded?.bundleID == "com.acme.phone", "an iPhone app is read through its wrapper")
    expect(sideloaded?.isMobileApp == true && sideloaded?.hasAppStoreReceipt == false, "…and without App Store details it isn't called an App Store app")
    try Data("x".utf8).write(to: root.appendingPathComponent("Phone.app/Wrapper/iTunesMetadata.plist"))
    expect(InstalledApp.read(at: root.path + "/Phone.app")?.hasAppStoreReceipt == true, "…with them it is")
    expect(AppScanner.scan(roots: [root.path]).contains { $0.name == "Phone" }, "a scan lists it: no app is silently left out")
    try fm.createDirectory(at: root.appendingPathComponent("Hollow.app"), withIntermediateDirectories: true)
    expect(InstalledApp.read(at: root.path + "/Hollow.app") == nil, "an empty folder named .app is still not an app")

    // Part of macOS is decided by where the bundle really is.
    func placed(_ path: String, id: String, receipt: Bool = false) -> InstalledApp {
        InstalledApp(path: "/Applications/X.app", name: "X", bundleID: id, version: "1", hasAppStoreReceipt: receipt, resolvedPath: path)
    }
    expect(placed("/System/Cryptexes/App/System/Applications/Safari.app", id: "com.apple.Safari").isSystemApp, "an app that resolves into /System is part of macOS")
    expect(!placed("/Applications/SF Symbols.app", id: "com.apple.SFSymbols").isSystemApp, "an Apple app that lives in /Applications is not part of macOS")
    expect(placed("/Applications/SF Symbols.app", id: "com.apple.SFSymbols").isAppleApp, "…but it is still recognised as Apple's")
    expect(!placed("/System/Applications/X.app", id: "com.apple.x", receipt: true).isSystemApp, "an App Store receipt always means App Store")
}

// MARK: - Tracked, check-only, helpers

section("Tracked, check-only and hand-off rules") {
    expect(AppManagement.sparkle.isTracked && AppManagement.electron.isTracked, "developer feeds are tracked")
    expect(AppManagement.installomator(label: "x").isTracked && AppManagement.github(repository: "a/b").isTracked, "installable sources are tracked")
    expect(!AppManagement.checkOnly(source: "GitHub releases").isTracked, "check-only is not tracked")
    expect(!AppManagement.helper(of: "claude").isTracked, "a helper is not tracked")
    expect(!AppManagement.untracked(reason: "x").isTracked, "untracked is not tracked")
    expect(AppManagement.checkOnly(source: "x").isCheckOnly && AppManagement.helper(of: "x").isUpdatedElsewhere, "the new states identify themselves")

    expect(!AppManagement.managed(by: "Setapp").isTracked && AppManagement.managed(by: "Setapp").isUpdatedElsewhere, "a Setapp app is Setapp's to update")

    let page = URL(string: "https://github.com/aseprite/aseprite/releases/tag/v1.3.19")!
    let notice = UpdateItem(id: "app:n", name: "N", source: .application, installedVersion: "1", availableVersion: "2", method: .manual(page: page))
    let real = UpdateItem(id: "app:r", name: "R", source: .application, installedVersion: "1", availableVersion: "2",
                          method: .download(Download(url: page, version: "2", origin: .electron)))
    let store = UpdateItem(id: "mas:1", name: "S", source: .appStore, installedVersion: "1", availableVersion: "2", method: .appStorePage(appID: "1"))
    let result = CheckResult(date: Date(), updates: [notice, real, store], apps: [], issues: [], checkedCounts: [:])
    var settings = Settings()
    expect(result.offered(settings).map(\.id) == ["app:r", "mas:1"], "a check-only notice is never offered, so never part of Update All")
    expect(result.notices(settings).map(\.id) == ["app:n"], "…it is listed as a notice instead")
    expect(result.heldBack(settings).isEmpty, "a notice is not 'held back' either")
    settings.ignored = ["app:n"]
    expect(result.notices(settings).isEmpty, "an ignored notice is not shown")
    settings.includeNameOnlyMatches = true
    expect(!result.offered(settings).contains { $0.method.isManual }, "no preference can put a notice into Update All")

    // A major upgrade waits for a decision, whatever the preferences say.
    var major = real
    major.id = "app:m"; major.isMajorUpgrade = true
    let upgrade = CheckResult(date: Date(), updates: [major, real], apps: [], issues: [], checkedCounts: [:])
    expect(upgrade.offered(settings).map(\.id) == ["app:r"], "a major upgrade is never part of Update All")
    expect(upgrade.needsReview(settings).map(\.id) == ["app:m"], "…it is listed for review")
    expect(upgrade.heldBack(settings).map(\.id) == ["app:m"], "…and `tmu check` shows it as held back")
    settings.ignored = ["app:m"]
    expect(upgrade.needsReview(settings).isEmpty, "…unless it is ignored")

    // The list of apps agrees with the disk after an update, without a new check.
    var record = AppRecord(path: "/Applications/R.app", name: "R", bundleID: "r", version: "1", management: .electron, status: .updateAvailable(version: "2"), link: page)
    var other = record
    other.path = "/Applications/Other.app"
    var done = CheckResult(date: Date(), updates: [real], apps: [other, record], issues: [], checkedCounts: [:])
    var item = real
    item.appPath = record.path
    done.markUpdated(item, version: "2.0.1")
    record = done.apps[1]
    expect(record.version == "2.0.1" && record.status == .upToDate && record.link == nil, "an updated app shows its new version at once")
    expect(done.apps[0] == other && done.updates.count == 1, "…and nothing else changes")
    done.issues = [SourceIssue(source: .npm, message: "x")]
    expect(!done.isComplete && upgrade.isComplete, "a check with a failed source is not a complete one")

    expect(UpdateMethod.manual(page: page).isHandOff && UpdateMethod.appStorePage(appID: "1").isHandOff && UpdateMethod.systemSettings.isHandOff,
           "notices, App Store pages and System Settings are hand-offs")
    expect(!UpdateMethod.download(Download(url: page, version: "2", origin: .electron)).isHandOff, "a download is installed, not handed off")
    expect(!UpdateMethod.manual(page: page).needsAdministrator && !UpdateMethod.appStorePage(appID: "1").needsAdministrator, "hand-offs never ask for the password")

    expect(AppResolver.untrackedReason(app("A.app", id: "com.acme.a", version: "1")) == "No known update source", "nothing known")
    expect(AppResolver.untrackedReason(app("A.app", id: "com.acme.a", version: "1", updater: .squirrel)).contains("Squirrel"), "a Squirrel app says so")
    expect(AppResolver.untrackedReason(app("A.app", id: "com.apple.dt.Thing", version: "1")).contains("Apple"), "an Apple app outside the App Store says so")
}

/// What one update run reported. Events arrive from the engine's task, so access is locked.
final class RaceLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [String] = []
    private var _outcome: UpdateOutcome?
    var lines: [String] { lock.withLock { _lines } }
    var outcome: UpdateOutcome? { lock.withLock { _outcome } }
    func add(_ line: String) { lock.withLock { _lines.append(line) } }
    func finish(_ outcome: UpdateOutcome) { lock.withLock { _outcome = outcome } }
}

// MARK: - The shared installer (real archives of real, signed bundles; no network)

print("• Installer checks")
do {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmu-installer-test-\(UUID().uuidString)")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    /// Builds a minimal app bundle, ad-hoc signed unless `sign` is false.
    func makeApp(at url: URL, bundleID: String, version: String, build: String = "10", key: String? = nil, sign: Bool = true) async throws {
        let macOS = url.appendingPathComponent("Contents/MacOS")
        try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
        try fm.copyItem(atPath: "/usr/bin/true", toPath: macOS.appendingPathComponent("Widget").path)
        var plist: [String: Any] = [
            "CFBundleIdentifier": bundleID, "CFBundleShortVersionString": version, "CFBundleVersion": build,
            "CFBundleExecutable": "Widget", "CFBundlePackageType": "APPL",
        ]
        if let key { plist["SUPublicEDKey"] = key }
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: url.appendingPathComponent("Contents/Info.plist"))
        if sign {
            let signed = await Shell.run("/usr/bin/codesign", ["--force", "--sign", "-", url.path])
            if !signed.ok { throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: signed.failureSummary]) }
        }
    }

    func makeArchive(_ name: String, bundleID: String = "com.acme.widget", version: String, build: String = "20", sign: Bool = true) async throws -> URL {
        let app = root.appendingPathComponent("stage-\(name)/Widget.app")
        try await makeApp(at: app, bundleID: bundleID, version: version, build: build, sign: sign)
        let archive = root.appendingPathComponent("\(name).zip")
        let created = await Shell.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", app.path, archive.path], timeout: 120)
        if !created.ok { throw NSError(domain: "test", code: 2, userInfo: [NSLocalizedDescriptionKey: created.failureSummary]) }
        return archive
    }

    let key = Curve25519.Signing.PrivateKey()
    let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
    func signature(_ archive: URL) throws -> String { try key.signature(for: Data(contentsOf: archive)).base64EncodedString() }

    // The "installed" copy: version 1.0, carrying the developer's public key.
    let installedURL = root.appendingPathComponent("Applications/Widget.app")
    try await makeApp(at: installedURL, bundleID: "com.acme.widget", version: "1.0", key: publicKey)
    let destination = root.appendingPathComponent("Applications/Widget.app")
    func installedVersion() -> String? { InstalledApp.read(at: destination.path)?.version }
    guard let installed = InstalledApp.read(at: installedURL.path) else { throw NSError(domain: "test", code: 3) }

    let remote = URL(string: "https://downloads.example.com/Widget.zip")!
    func attempt(_ archive: URL, _ configure: (inout Installer.Request) -> Void) async -> String? {
        var request = Installer.Request(url: remote)
        configure(&request)
        let work = root.appendingPathComponent("work-\(UUID().uuidString)")
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        // The installer consumes the file it is given, so hand it a copy.
        let copy = work.appendingPathComponent(archive.lastPathComponent)
        try? fm.copyItem(at: archive, to: copy)
        do {
            try await Installer.install(archive: copy, request, over: installed, destination: destination, work: work, log: { _ in })
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    let good = try await makeArchive("good", version: "2.0")
    let goodHash = try Installer.sha256(of: good)
    let goodHash512 = try Installer.sha512Base64(of: good)
    expect(goodHash.count == 64 && goodHash == goodHash.lowercased(), "SHA-256 is 64 lower-case hex characters")
    expect(Data(base64Encoded: goodHash512)?.count == 64, "SHA-512 is 64 bytes, base64")

    // Checksums.
    var reason = await attempt(good) { $0.sha256 = String(repeating: "0", count: 64) }
    expect(reason?.contains("checksum") == true, "a file that doesn't match its SHA-256 is refused (\(reason ?? "installed!"))")
    reason = await attempt(good) { $0.sha512 = "AAAA" }
    expect(reason?.contains("checksum") == true, "a file that doesn't match its SHA-512 is refused (\(reason ?? "installed!"))")

    // A right checksum is not enough: without a developer team to hold the download to, and
    // without the developer's signature, nothing is installed.
    reason = await attempt(good) { $0.sha256 = goodHash.uppercased(); $0.requiresGatekeeper = true }
    expect(reason?.contains("identified developer") == true, "a matching checksum alone does not replace an app with no developer team (\(reason ?? "installed!"))")
    reason = await attempt(good) { $0.sha512 = goodHash512 }
    expect(reason != nil, "…nor does a matching SHA-512")
    reason = await attempt(good) { $0.sha256 = goodHash; $0.expectedTeamID = "ABCDE12345" }
    expect(reason?.contains("developer its source names") == true, "a download not signed by the team its source names is refused (\(reason ?? "installed!"))")

    // The developer's own signature.
    reason = await attempt(good) { $0.checksSparkleSignature = true; $0.edSignature = nil }
    expect(reason?.contains("no signature") == true, "an app that requires signed updates refuses an unsigned one (\(reason ?? "installed!"))")
    let stranger = try Curve25519.Signing.PrivateKey().signature(for: Data(contentsOf: good)).base64EncodedString()
    reason = await attempt(good) { $0.checksSparkleSignature = true; $0.edSignature = stranger }
    expect(reason?.contains("developer key") == true, "a signature from another key is refused (\(reason ?? "installed!"))")

    // Signed correctly, but the wrong thing inside.
    let other = try await makeArchive("other", bundleID: "com.acme.other", version: "2.0")
    let otherSignature = try signature(other)
    reason = await attempt(other) { $0.checksSparkleSignature = true; $0.edSignature = otherSignature }
    expect(reason?.contains("did not contain") == true || reason?.contains("different app") == true, "a different app is refused (\(reason ?? "installed!"))")

    let unsigned = try await makeArchive("unsigned", version: "2.0", sign: false)
    let unsignedSignature = try signature(unsigned)
    reason = await attempt(unsigned) { $0.checksSparkleSignature = true; $0.edSignature = unsignedSignature }
    expect(reason?.contains("code signature is not valid") == true, "an app with no code signature is refused (\(reason ?? "installed!"))")

    let older = try await makeArchive("older", version: "0.9")
    let olderSignature = try signature(older)
    reason = await attempt(older) { $0.checksSparkleSignature = true; $0.edSignature = olderSignature }
    expect(reason?.contains("older") == true, "an older version is refused (\(reason ?? "installed!"))")

    let olderBuild = try await makeArchive("older-build", version: "1.0", build: "5")
    let olderBuildSignature = try signature(olderBuild)
    reason = await attempt(olderBuild) { $0.checksSparkleSignature = true; $0.edSignature = olderBuildSignature }
    expect(reason?.contains("older") == true, "the same version with a lower build number is refused (\(reason ?? "installed!"))")

    let page = root.appendingPathComponent("login.zip")
    try Data("<!DOCTYPE html><html><body>Please sign in</body></html>".utf8).write(to: page)
    let pageSignature = try signature(page)
    reason = await attempt(page) { $0.checksSparkleSignature = true; $0.edSignature = pageSignature }
    expect(reason?.contains("web page") == true, "a web page served in place of the download is reported as that (\(reason ?? "installed!"))")

    let package = root.appendingPathComponent("Widget.pkg")
    try Data("xar!".utf8).write(to: package)
    let packageSignature = try signature(package)
    reason = await attempt(package) { $0.checksSparkleSignature = true; $0.edSignature = packageSignature }
    expect(reason?.contains("installer") == true, "an installer package is not run (\(reason ?? "installed!"))")

    // Built for another processor. Real one-processor executables, cut from a universal one.
    let arm = NSBundleExecutableArchitectureARM64, intel = NSBundleExecutableArchitectureX86_64
    expect(Installer.canRun([arm, intel], insteadOf: [intel], isArm: false), "a universal app runs anywhere")
    expect(!Installer.canRun([arm], insteadOf: [intel], isArm: false), "an Apple silicon app doesn't run on Intel")
    expect(!Installer.canRun([intel], insteadOf: [arm], isArm: true), "an Intel app doesn't replace an Apple silicon one")
    expect(Installer.canRun([intel], insteadOf: [intel], isArm: true), "…but may replace another Intel one")
    expect(Installer.canRun([], insteadOf: [arm], isArm: true), "an app whose processor can't be told is judged by the other checks")
    let foreignApp = root.appendingPathComponent("stage-foreign/Widget.app")
    try await makeApp(at: foreignApp, bundleID: "com.acme.widget", version: "2.0", build: "20", sign: false)
    let wrongCPU = AppResolver.isArm ? "x86_64" : "arm64e"
    let thinned = await Shell.run("/usr/bin/lipo", ["/usr/bin/true", "-thin", wrongCPU, "-output", foreignApp.path + "/Contents/MacOS/Widget"], timeout: 30)
    expect(thinned.ok, "the test executable could be made (\(thinned.failureSummary))")
    _ = await Shell.run("/usr/bin/codesign", ["--force", "--sign", "-", foreignApp.path], timeout: 60)
    let foreign = root.appendingPathComponent("foreign.zip")
    _ = await Shell.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", foreignApp.path, foreign.path], timeout: 60)
    let foreignSignature = try signature(foreign)
    reason = await attempt(foreign) { $0.checksSparkleSignature = true; $0.edSignature = foreignSignature }
    expect(reason?.contains("processor") == true, "a download for another processor is refused (\(reason ?? "installed!"))")

    // A source that announces 2.0 while its download is still the copy that is installed.
    let same = root.appendingPathComponent("same.zip")
    _ = await Shell.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", installedURL.path, same.path], timeout: 60)
    let sameSignature = try signature(same)
    reason = await attempt(same) { $0.checksSparkleSignature = true; $0.edSignature = sameSignature }
    expect(reason?.contains("already installed") == true, "the copy that is already installed isn't called an update (\(reason ?? "installed!"))")

    expect(installedVersion() == "1.0", "after every refusal the installed copy is untouched (got \(installedVersion() ?? "nil"))")

    // An unsigned download is only acceptable over HTTPS.
    var plainHTTP = Installer.Request(url: URL(string: "http://downloads.example.com/Widget.zip")!)
    plainHTTP.sha256 = goodHash
    let work = root.appendingPathComponent("work-http")
    try fm.createDirectory(at: work, withIntermediateDirectories: true)
    let httpCopy = work.appendingPathComponent("good.zip")
    try fm.copyItem(at: good, to: httpCopy)
    var httpReason: String?
    do {
        try await Installer.install(archive: httpCopy, plainHTTP, over: installed, destination: destination, work: work, log: { _ in })
    } catch { httpReason = error.localizedDescription }
    expect(httpReason?.contains("HTTPS") == true, "a download that is neither signed nor HTTPS is refused (\(httpReason ?? "installed!"))")

    // And the one that must work: the developer's signature, a newer version, the same app.
    let goodSignature = try signature(good)
    reason = await attempt(good) { $0.checksSparkleSignature = true; $0.edSignature = goodSignature; $0.sha256 = goodHash; $0.sha512 = goodHash512 }
    expect(reason == nil, "a correctly signed newer version installs (\(reason ?? ""))")
    expect(installedVersion() == "2.0", "the installed copy is now the new version (got \(installedVersion() ?? "nil"))")
    let intact = await Shell.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", destination.path])
    expect(intact.ok, "the installed copy's code signature is intact")

    // An app can install its own waiting update the moment TrueMacUpdater quits it (Squirrel does),
    // so the copy on disk can change between the check and the swap. The whole path runs here:
    // the engine, a signed download from a file, and another program replacing the app meanwhile.
    do {
        let racing = root.appendingPathComponent("Racing/Widget.app")
        func place(_ version: String, build: String) async throws {
            let fresh = root.appendingPathComponent("fresh-\(UUID().uuidString)/Widget.app")
            try await makeApp(at: fresh, bundleID: "com.acme.widget", version: version, build: build, key: publicKey)
            try? fm.removeItem(at: racing)
            try fm.createDirectory(at: racing.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: fresh, to: racing)
        }
        /// Updates 1.0 to `offered`. When the installer logs a line starting with `moment`, the app
        /// on disk is replaced by `replacement`, as its own updater would do.
        func race(offered: String, archive: URL, at moment: String?, replacement: URL?) async throws -> (UpdateOutcome?, [String]) {
            let update = SparkleUpdate(downloadURL: archive, build: "20", shortVersion: offered, edSignature: try signature(archive), expectedLength: nil)
            let item = UpdateItem(id: "app:com.acme.widget", name: "Widget", source: .application, installedVersion: "1.0",
                                  availableVersion: offered, method: .sparkle(update), appPath: racing.path, bundleID: "com.acme.widget")
            var engine = Engine(roots: [])
            engine.installs = LookupCache(file: root.appendingPathComponent("installs-\(UUID().uuidString).json"), keepFor: 60)
            let seen = RaceLog()
            await engine.update([item], runningApps: .updateInPlace) { event in
                switch event {
                case .log(_, let line):
                    seen.add(line)
                    if let moment, let replacement, line.hasPrefix(moment) {
                        try? FileManager.default.removeItem(at: racing)
                        try? FileManager.default.copyItem(at: replacement, to: racing)
                    }
                case .finished(_, let outcome): seen.finish(outcome)
                case .started: break
                }
            }
            return (seen.outcome, seen.lines)
        }
        func onDisk() -> String? { InstalledApp.read(at: racing.path)?.version }

        // The archive holds exactly the copy the app's own updater installs.
        let own = root.appendingPathComponent("own/Widget.app")
        try await makeApp(at: own, bundleID: "com.acme.widget", version: "2.0", build: "20", key: publicKey)
        let ownArchive = root.appendingPathComponent("own.zip")
        _ = await Shell.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", own.path, ownArchive.path], timeout: 60)
        let newer = root.appendingPathComponent("newer/Widget.app")
        try await makeApp(at: newer, bundleID: "com.acme.widget", version: "3.0", build: "30", key: publicKey)
        let between = root.appendingPathComponent("between/Widget.app")
        try await makeApp(at: between, bundleID: "com.acme.widget", version: "1.5", build: "15", key: publicKey)

        try await place("1.0", build: "10")
        var (result, lines) = try await race(offered: "2.0", archive: ownArchive, at: nil, replacement: nil)
        expect(result == .updated(newVersion: "2.0") && onDisk() == "2.0", "left alone, the update installs (\(String(describing: result)))")

        try await place("1.0", build: "10")
        (result, lines) = try await race(offered: "2.0", archive: ownArchive, at: "Downloading", replacement: own)
        expect(result == .updated(newVersion: "2.0"), "an app that updated itself during the download is updated, not failed (\(String(describing: result)))")
        expect(lines.contains { $0.contains("updated itself") }, "…and the log says who did it")

        // The row can be out of date before the update starts ("Try Again" after the race).
        (result, lines) = try await race(offered: "2.0", archive: ownArchive, at: nil, replacement: nil)
        expect(result == .updated(newVersion: "2.0"), "an app already on the offered version is updated, not failed (\(String(describing: result)))")
        expect(!lines.contains { $0.hasPrefix("Downloading") }, "…without downloading it again")

        // A newer copy than the download must survive, whenever it arrives.
        for moment in ["Downloading", "Developer signature", "Installing to"] {
            try await place("1.0", build: "10")
            (result, _) = try await race(offered: "2.0", archive: ownArchive, at: moment, replacement: newer)
            expect(onDisk() == "3.0", "a newer copy that arrives at “\(moment)” is not replaced with an older one (now \(onDisk() ?? "nil"))")
            expect(result == .updated(newVersion: "3.0"), "…and is reported as what is installed (\(String(describing: result)))")
        }

        // Changed, but not to what was offered: left alone, and not called a success.
        try await place("1.0", build: "10")
        (result, _) = try await race(offered: "2.0", archive: ownArchive, at: "Installing to", replacement: between)
        expect(onDisk() == "1.5", "an app that changed meanwhile is left as it is (now \(onDisk() ?? "nil"))")
        if case .failed(let why)? = result { expect(why.contains("changed while"), "…with the reason (\(why))") }
        else { expect(false, "…and is not reported as updated (\(String(describing: result)))") }

        // The honest failure stays: the source announces 2.0, its download is still 1.0.
        try await place("1.0", build: "10")
        let staleArchive = root.appendingPathComponent("stale.zip")
        _ = await Shell.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", racing.path, staleArchive.path], timeout: 60)
        (result, _) = try await race(offered: "2.0", archive: staleArchive, at: nil, replacement: nil)
        if case .failed(let why)? = result { expect(why.contains("already installed"), "a download that hasn't changed yet is still a failure (\(why))") }
        else { expect(false, "a download that hasn't changed yet is still a failure (\(String(describing: result)))") }
    }

    // The developer check wants a certificate from Apple, not a team name written in a signature.
    expect(!CodeSignature.isSigned(at: destination.path, byTeam: "ABCDE12345"), "an ad-hoc signed app is never 'signed by' any team")
    expect(!CodeSignature.isSigned(at: "/System/Applications/Calculator.app", byTeam: "ABCDE12345"), "an Apple app is not signed by some other team")
    expect(!CodeSignature.isSigned(at: destination.path, byTeam: "X\" or anchor apple or \"Y"), "text that isn't a team id is refused before it reaches the requirement")
    expect(CodeSignature.isTeamID("6J55SF39UH") && !CodeSignature.isTeamID("short") && !CodeSignature.isTeamID("ABCDE1234\""), "team ids are 10 letters and digits")

    // A key that is present but unreadable means "signed updates required", not "no key".
    var brokenKey = installed
    brokenKey.sparklePublicKey = "not-a-key"
    var brokenReason: String?
    do {
        _ = try Sparkle.verifyEdSignature(archive: good, signature: goodSignature, publicKey: brokenKey.sparklePublicKey)
    } catch { brokenReason = error.localizedDescription }
    expect(brokenReason?.contains("can't be read") == true, "an unreadable update key refuses the update instead of skipping the check")
    expect(FeedDiscovery.sparkleFeed(for: brokenKey) == nil, "an unreadable key never unlocks a discovered feed")

    // No bundle identifier, nothing to compare.
    var anonymous = installed
    anonymous.bundleID = nil
    var anonymousReason: String?
    let anonymousWork = root.appendingPathComponent("work-anonymous")
    try fm.createDirectory(at: anonymousWork, withIntermediateDirectories: true)
    let anonymousCopy = anonymousWork.appendingPathComponent("good.zip")
    try fm.copyItem(at: good, to: anonymousCopy)
    var signedRequest = Installer.Request(url: remote)
    signedRequest.checksSparkleSignature = true
    signedRequest.edSignature = goodSignature
    do {
        try await Installer.install(archive: anonymousCopy, signedRequest, over: anonymous, destination: destination, work: anonymousWork, log: { _ in })
    } catch { anonymousReason = error.localizedDescription }
    expect(anonymousReason?.contains("bundle identifier") == true, "an app with no bundle identifier is never replaced (\(anonymousReason ?? "installed!"))")

    // A feed over plain HTTP is only read when the app signs its updates.
    var insecureFeed = installed
    insecureFeed.sparklePublicKey = nil
    insecureFeed.sparkleFeed = URL(string: "http://updates.example.com/appcast.xml")
    var feedReason: String?
    do { _ = try await Sparkle.check(insecureFeed) } catch { feedReason = error.localizedDescription }
    expect(feedReason?.contains("securely") == true, "an HTTP feed for an app that doesn't sign its updates is not read (\(feedReason ?? "it was read"))")

    // Redirected off HTTPS.
    var redirected = Installer.Request(url: remote)
    redirected.sha256 = goodHash
    redirected.servedFrom = URL(string: "http://mirror.example.com/Widget.zip")
    let redirectWork = root.appendingPathComponent("work-redirect")
    try fm.createDirectory(at: redirectWork, withIntermediateDirectories: true)
    let redirectCopy = redirectWork.appendingPathComponent("good.zip")
    try fm.copyItem(at: good, to: redirectCopy)
    var redirectReason: String?
    do {
        try await Installer.install(archive: redirectCopy, redirected, over: installed, destination: destination, work: redirectWork, log: { _ in })
    } catch { redirectReason = error.localizedDescription }
    expect(redirectReason?.contains("HTTPS") == true, "a download redirected to plain HTTP is refused (\(redirectReason ?? "installed!"))")

    // Links.
    expect(URL(string: "https://example.com/a.pkg")!.isSecureWeb, "an https address is a secure link")
    for bad in ["http://example.com/a", "file:///tmp/a", "smb://host/a", "javascript:alert(1)", "https://user:pw@example.com/a", "https://localhost/a"] {
        expect(URL(string: bad)?.isSecureWeb != true, "\(bad) is not a secure link")
    }

    // Request construction: what each source asks the installer to check.
    let download = Download(url: remote, version: "2.0", sha256: goodHash, expectedTeamID: "ABCDE12345", origin: .installomator(label: "widget"))
    let fromDownload = Installer.Request(download)
    expect(fromDownload.requiresGatekeeper && fromDownload.sha256 == goodHash && fromDownload.expectedTeamID == "ABCDE12345" && !fromDownload.checksSparkleSignature,
           "a catalog download is checked by checksum, team and Gatekeeper")
    let fromSparkle = Installer.Request(SparkleUpdate(downloadURL: remote, build: "20", shortVersion: "2.0", edSignature: "sig", expectedLength: nil))
    expect(fromSparkle.checksSparkleSignature && fromSparkle.edSignature == "sig" && !fromSparkle.requiresGatekeeper,
           "a Sparkle download is checked by the developer's signature")
} catch {
    failures += 1
    print("  ✗ setup failed: \(error.localizedDescription)")
}

// MARK: - The decision chain (the parts that need no network)

print("• Deciding where an app's updates come from")
do {
    let catalog = try CaskCatalog.parse(Data(directCatalogJSON.utf8))
    // Own feeds, Installomator and GitHub all need the network; with them off, every answer
    // here comes from the bundle and the catalog alone.
    let offline: Set<Engine.SourceKind> = [.sparkle, .electron, .installomator, .github, .website]
    func resolver(homebrew: Bool, installed: [String: String] = [:], outdated: [String: Homebrew.Outdated.Entry] = [:]) -> AppResolver {
        AppResolver(hasHomebrew: homebrew, catalog: catalog, caskForApp: installed, outdatedCasks: outdated,
                    labels: InstallomatorLoader(), disabled: offline)
    }
    let noBrew = resolver(homebrew: false)
    let withBrew = resolver(homebrew: true)

    // A plain cask installs directly, with or without Homebrew.
    for (name, chain) in [("without Homebrew", noBrew), ("with Homebrew", withBrew)] {
        let old = await chain.resolve(app("Plain.app", id: "example.plain.app", version: "1.0", team: "ABCDE12345"))
        expect(old.record.management == .catalog(token: "plain", confidence: .verified), "\(name): a plain cask is a tracked catalog app")
        if case .download(let download)? = old.item?.method {
            expect(download.origin == .cask(token: "plain") && download.sha256 != nil, "\(name): its update is a direct, checksummed download")
        } else {
            expect(false, "\(name): a plain cask should update by direct download, never through Homebrew (got \(String(describing: old.item?.method)))")
        }
        expect(old.item?.confidence == .verified && old.record.status == .updateAvailable(version: "2.0"), "\(name): the update is verified and shows the new version")
        let current = await chain.resolve(app("Plain.app", id: "example.plain.app", version: "2.0", team: "ABCDE12345"))
        expect(current.item == nil && current.record.status == .upToDate, "\(name): the current version is up to date")
    }

    // An app with no developer team can't have a download verified, so none is offered as one.
    let unsignedNoBrew = await noBrew.resolve(app("Plain.app", id: "example.plain.app", version: "1.0"))
    expect(unsignedNoBrew.record.management == .checkOnly(source: "Homebrew catalog"), "an unsigned app without Homebrew is check-only")
    expect(unsignedNoBrew.item?.method == .manual(page: URL(string: "https://plain.example/Plain-2.0.zip")!), "…with a link to the new version")
    let unsignedBrew = await withBrew.resolve(app("Plain.app", id: "example.plain.app", version: "1.0"))
    expect(unsignedBrew.item?.method == .brewAdopt(token: "plain"), "an unsigned app with Homebrew goes through Homebrew, as before")

    // A match by name only is still held for review, even though it installs directly.
    let nameOnly = await noBrew.resolve(app("Unhashed.app", id: "com.unrelated.thing", version: "1.0", team: "ABCDE12345"))
    expect(nameOnly.item?.confidence == .nameOnly, "a name-only match is marked for review")
    expect(nameOnly.record.management == .catalog(token: "unhashed", confidence: .nameOnly), "…and recorded as a name match")

    // An installer package: Homebrew runs it when Homebrew is there…
    let packagedApp = app("packaged.us.app", id: "us.packaged.xos", version: "7.0")
    let adopted = await withBrew.resolve(packagedApp)
    expect(adopted.item?.method == .brewAdopt(token: "packaged"), "with Homebrew, an installer-package cask goes through Homebrew")
    expect(adopted.record.management.isTracked, "…and the app is tracked")
    // …and without it the app is check-only, with a link to the new version.
    let noticed = await noBrew.resolve(packagedApp)
    expect(noticed.record.management == .checkOnly(source: "Homebrew catalog"), "without Homebrew, it is check-only")
    expect(noticed.item?.method == .manual(page: URL(string: "https://packaged.example/P.pkg")!), "…with a link to where the new version is")
    expect(noticed.record.link?.absoluteString == "https://packaged.example/P.pkg", "…and the record carries the same link")
    expect(noticed.record.status == .updateAvailable(version: "7.2.5"), "…and says which version is out")
    let noticedCurrent = await noBrew.resolve(app("packaged.us.app", id: "us.packaged.xos", version: "7.2.5"))
    expect(noticedCurrent.record.management == .checkOnly(source: "Homebrew catalog") && noticedCurrent.item == nil && noticedCurrent.record.status == .upToDate,
           "a check-only app at the newest version is up to date, with nothing to do")

    // A cask this Mac can't run is never offered.
    let future = await noBrew.resolve(app("Future.app", id: "com.acme.future", version: "1.0"))
    expect(future.item == nil, "an update that needs a newer macOS is not offered")

    // Launchers, macOS apps and Homebrew-installed apps are settled before any source is asked.
    let helper = await noBrew.resolve(InstalledApp(path: "/Users/x/Applications/Handler.app", name: "Handler", bundleID: "com.acme.handler",
                                                   version: "1.0", externalExecutable: "/Users/x/.local/bin/claude"))
    expect(helper.record.management == .helper(of: "claude") && helper.item == nil, "a launcher is a helper of the program it opens")
    let system = await noBrew.resolve(InstalledApp(path: "/Applications/Safari.app", name: "Safari", bundleID: "com.apple.Safari",
                                                   version: "27.2", resolvedPath: "/System/Cryptexes/App/System/Applications/Safari.app"))
    expect(system.record.management == .system && system.record.status == .upToDate, "an app inside /System is part of macOS")

    let entry = Homebrew.Outdated.Entry(name: "plain", installed: "1.0", current: "2.0,77", pinned: false)
    let brewed = resolver(homebrew: true, installed: ["plain.app": "plain"], outdated: ["plain": entry])
    let managed = await brewed.resolve(app("Plain.app", id: "example.plain.app", version: "1.0", team: "ABCDE12345"))
    expect(managed.item?.method == .brewCask(token: "plain") && managed.homebrewToken == "plain", "an app Homebrew installed keeps updating through Homebrew")
    var pinnedEntry = entry
    pinnedEntry.pinned = true
    let pinned = await resolver(homebrew: true, installed: ["plain.app": "plain"], outdated: ["plain": pinnedEntry])
        .resolve(app("Plain.app", id: "example.plain.app", version: "1.0", team: "ABCDE12345"))
    expect(pinned.item == nil && pinned.homebrewToken == "plain", "a cask pinned in Homebrew is left alone")
    if case .unknown(let why) = pinned.record.status {
        expect(why.contains("Pinned") && why.contains("2.0"), "…and All Apps says why, and what is out (\(why))")
    } else { expect(false, "a pinned, outdated app must not be called up to date") }

    var webApp = app("Plain.app", id: "example.plain.app", version: "1.0", team: "ABCDE12345")
    webApp.webAppBrowser = "Google Chrome"
    let web = await noBrew.resolve(webApp)
    expect(web.record.management == .helper(of: "Google Chrome") && web.item == nil, "a web app belongs to its browser, whatever its name matches")
    let setapp = await noBrew.resolve(InstalledApp(path: "/Applications/Setapp/Plain.app", name: "Plain", bundleID: "example.plain.app", version: "1.0", teamID: "ABCDE12345"))
    expect(setapp.record.management == .managed(by: "Setapp") && setapp.item == nil, "a Setapp app is never replaced with the ordinary edition")

    // A major upgrade held back by the feed must not come in through the catalog instead. The
    // catalog knows 2.0; the feed calls that a major upgrade.
    func feedOffer(_ items: String) async throws -> UpdateItem? {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("tmu-feed-\(UUID().uuidString).xml")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("<rss xmlns:sparkle=\"http://www.andymatuschak.org/xml-namespaces/sparkle\"><channel>\(items)</channel></rss>".utf8).write(to: file)
        var subject = app("Plain.app", id: "example.plain.app", version: "1.0", build: "1.0", team: "ABCDE12345")
        subject.sparkleFeed = file
        subject.sparklePublicKey = SelfUpdate.publicKey   // only signed apps may use a feed that isn't https
        return await AppResolver(hasHomebrew: false, catalog: catalog, caskForApp: [:], outdatedCasks: [:],
                                 labels: InstallomatorLoader(), disabled: [.installomator, .github, .website]).resolve(subject).item
    }
    func feedItem(_ version: String, _ file: String, major: Bool = false) -> String {
        "<item><sparkle:version>\(version)</sparkle:version>"
            + (major ? "<sparkle:minimumAutoupdateVersion>\(version)</sparkle:minimumAutoupdateVersion>" : "")
            + "<enclosure url=\"https://plain.example.com/\(file)\" length=\"1\"/></item>"
    }
    let ordinary = try await feedOffer(feedItem("1.5", "a.zip"))
    expect(ordinary?.availableVersion == "1.5" && ordinary?.fallback != nil, "an ordinary feed update can fall back to the catalog")
    let held = try await feedOffer(feedItem("1.5", "a.zip") + feedItem("2.0", "b.zip", major: true))
    expect(held?.availableVersion == "1.5" && held?.isMajorUpgrade == false && held?.fallback == nil,
           "with a major upgrade held back, the catalog's copy is no fallback")
    let packaged = try await feedOffer(feedItem("2.0", "b.pkg", major: true))
    expect(packaged?.availableVersion == "2.0" && packaged?.isMajorUpgrade == true,
           "a major upgrade the catalog delivers is still held for review")

    // An update already installed isn't offered again, even when source and app disagree on its number.
    let memory = FileManager.default.temporaryDirectory.appendingPathComponent("tmu-installs-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: memory) }
    var engine = Engine(roots: [])
    engine.installs = LookupCache(file: memory, keepFor: .greatestFiniteMagnitude)
    let before = app("Plain.app", id: "example.plain.app", version: "1.0", build: "10", team: "ABCDE12345")
    let after = app("Plain.app", id: "example.plain.app", version: "1.9", build: "20", team: "ABCDE12345")
    if let offer = await noBrew.resolve(before).item {
        expect(!engine.isAlreadyInstalled(offer, before), "an update that was never installed is offered")
        engine.rememberInstall(offer, after)
        let again = await noBrew.resolve(after).item
        expect(again?.availableVersion == "2.0", "by number alone, the installed update still looks out of date")
        expect(again.map { engine.isAlreadyInstalled($0, after) } == true, "…but it is known to be installed")
        engine.installs = LookupCache(file: memory, keepFor: .greatestFiniteMagnitude)
        expect(engine.isAlreadyInstalled(offer, after), "…also after a restart")
        var newerOffer = offer
        newerOffer.availableVersion = "2.1"
        expect(!engine.isAlreadyInstalled(newerOffer, after), "the next version is offered")
        expect(!engine.isAlreadyInstalled(offer, before), "going back to an older copy brings the offer back")
        var brewOffer = offer
        brewOffer.method = .brewCask(token: "plain")
        expect(!engine.isAlreadyInstalled(brewOffer, after), "Homebrew's own record decides for Homebrew's apps")
    } else { expect(false, "the older copy should be offered an update") }

    let selfUpdated = await brewed.resolve(app("Plain.app", id: "example.plain.app", version: "2.0"))
    expect(selfUpdated.item == nil && selfUpdated.record.status == .upToDate, "…unless it already updated itself")

    // Two bundles sharing one bundle identifier get ids of their own.
    var twins = resolver(homebrew: false)
    twins.sharedBundleIDs = ["example.plain.app"]
    let twinA = await twins.resolve(app("Plain.app", id: "example.plain.app", version: "1.0", team: "ABCDE12345"))
    expect(twinA.item?.id == "app:/Applications/Plain.app", "apps that share a bundle id are told apart by path (got \(twinA.item?.id ?? "nil"))")
    let single = await noBrew.resolve(app("Plain.app", id: "example.plain.app", version: "1.0", team: "ABCDE12345"))
    expect(single.item?.id == "app:example.plain.app", "…while an app with its own bundle id keeps the usual id")

    // Nothing knows the app.
    let unknown = await noBrew.resolve(app("Mystery.app", id: "com.nobody.mystery", version: "1.0"))
    expect(unknown.record.management == .untracked(reason: "No known update source") && unknown.item == nil, "an app nothing knows is Not Tracked, with the reason")
    let apple = await noBrew.resolve(app("Xcode-beta.app", id: "com.apple.dt.Xcode", version: "27.0"))
    if case .untracked(let why) = apple.record.management {
        expect(why.contains("Apple"), "an Apple app outside the App Store and outside /System is Not Tracked, and says why")
    } else {
        expect(false, "an Apple developer tool must not be called part of macOS (got \(apple.record.management))")
    }
}

// MARK: - News feeds, companions, borrowed icons

section("News feed of the developer's website") {
    // Captured from filezilla-project.org on 25 December 2026; the articles are shortened.
    let html = """
    <head><meta charset="utf-8"/>
        <link rel="stylesheet" type="text/css" href="style.css" />
        <link rel="alternate" type="application/atom+xml" title="FileZilla News" href="newsfeed.php" /></head>
    """
    let site = "filezilla-project.org"
    let front = URL(string: "https://filezilla-project.org/")!
    expect(NewsFeed.feeds(inHTML: html, page: front, domain: site).map(\.absoluteString) == ["https://filezilla-project.org/newsfeed.php"],
           "the front page names its news feed")
    for bad in [#"<link rel="alternate" type="application/rss+xml" href="https://evil.example/feed">"#,
                #"<link rel="alternate" type="application/rss+xml" href="http://filezilla-project.org/feed">"#,
                #"<link rel="alternate" type="text/html" href="/de/">"#,
                #"<link rel="stylesheet" type="application/rss+xml" href="/feed">"#] {
        expect(NewsFeed.feeds(inHTML: bad, page: front, domain: site).isEmpty, "not a feed of this site: \(bad)")
    }

    func entry(_ title: String) -> String {
        """
         <entry>
           <title>\(title)</title>
           <link href="https://filezilla-project.org/"/>
           <id>filezilla-project.org:2026-12-08T13:01:00Z</id>
           <summary type="xhtml"><div xmlns="http://www.w3.org/1999/xhtml"><h4>Fixed:</h4><title>FileZilla Client 99.0 released</title></div></summary>
         </entry>
        """
    }
    func feed(_ titles: [String]) -> Data {
        Data(("<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<feed xmlns=\"http://www.w3.org/2005/Atom\"><title>FileZilla News</title>"
            + titles.map(entry).joined() + "</feed>").utf8)
    }
    let titles = ["FileZilla Server 1.13.2 released", "FileZilla Server 1.13.1 released", "FileZilla Server 1.13.0 released",
                  "FileZilla Client 3.72.1 released", "FileZilla Client 3.72.0 released", "FileZilla Client 3.72.0-rc1 released",
                  "FileZilla Server 1.13.0-beta1 released", "FileZilla Client 3.71.1 released", "FileZilla Client 3.71.0 released",
                  "FileZilla Client 3.70.6 released"]
    let entries = NewsFeed.parse(feed(titles)) ?? []
    expect(entries.map(\.title) == titles, "every entry is read, and a title inside an article is not one")
    expect(entries.first?.link == "https://filezilla-project.org/", "an entry's link is read")
    expect(NewsFeed.parse(Data("<!DOCTYPE html><html><body>Down for maintenance</body></html>".utf8)) == nil, "a web page is not an empty feed")
    expect(NewsFeed.parse(Data("".utf8)) == nil, "no answer is not an empty feed")
    expect(NewsFeed.parse(Data("<feed><entry><title>FileZilla Client 3.7".utf8)) == nil, "half a feed is not a feed")

    // The names come from the app's real Info.plist.
    let info: [String: Any] = ["CFBundleName": "FileZilla", "CFBundleLongVersionString": "FileZilla Client 3.72.1",
                               "CFBundleGetInfoString": "FileZilla Client 3.72.1, Copyright (C) 2004-2026  Tim Kosse, Website: https://filezilla-project.org"]
    let names = InstalledApp.productNames(info, fileName: "FileZilla", version: "3.72.1")
    expect(names == ["FileZilla", "FileZilla Client"], "the app's full name is read from its version text (\(names))")
    expect(InstalledApp.productNames(["CFBundleGetInfoString": "Version 1.2"], fileName: "Foo", version: "1.2") == ["Foo"], "a text without the app's name adds nothing")
    expect(InstalledApp.productNames(["CFBundleGetInfoString": "Foo Pro 1.25"], fileName: "Foo", version: "1.2") == ["Foo"], "1.2 is not read out of 1.25")

    let releases = NewsFeed.releases(in: entries, names: names, domain: site)
    expect(releases.map(\.version) == ["3.72.1", "3.72.0", "3.71.1", "3.71.0", "3.70.6"], "the server and the test versions are left out (\(releases.map(\.version)))")
    expect(NewsFeed.newest(releases)?.version == "3.72.1", "the newest one is found")
    expect(NewsFeed.newest(NewsFeed.releases(in: entries, names: ["FileZilla Server"], domain: site))?.version == "1.13.2", "the server finds its own")
    expect(NewsFeed.releases(in: entries, names: ["FileZilla"], domain: site).isEmpty, "a name that is only the start of the product's is not enough")

    func said(_ title: String, _ name: String = "Foo") -> String? { NewsFeed.version(announcedBy: title, for: name) }
    expect(said("Foo 2.0 released") == "2.0" && said("Foo v2.0.1") == "2.0.1" && said("foo version 2.0 is now available!") == "2.0", "common ways to announce a version")
    for title in ["Foo 2.0 beta released", "Foo 2.0-rc1", "Foo 2.0 for Windows", "Why Foo 2.0 released late", "Foo Lite 2.0", "Foo 2026", "Foo 2.0 released, 3.0 next", ""] {
        expect(said(title) == nil, "“\(title)” announces no version of Foo")
    }
    let offsite = NewsFeed.releases(in: [.init(title: "Foo 2.0", link: "https://evil.example/foo.dmg"), .init(title: "Foo 1.9", link: "/news/19")], names: ["Foo"], domain: "foo.example")
    expect(offsite.map(\.page.absoluteString) == ["https://foo.example/", "https://foo.example/news/19"], "a link that leaves the site is replaced by the front page")

    expect(NewsFeed.domains(forBundleID: "org.filezilla-project.filezilla") == ["filezilla-project.org"], "the site a bundle identifier stands for")
    expect(NewsFeed.domains(forBundleID: "uk.co.acme.app") == ["co.uk", "acme.co.uk"], "…with a second-level country domain")
    for shared in ["com.github.someone.app", "io.github.someone.app", "com.apple.Thing", "app", "com.foo", nil] {
        expect(NewsFeed.domains(forBundleID: shared).isEmpty, "\(shared ?? "no identifier") stands for no developer's site")
    }
    expect(!NewsFeed.isOn("foo.org", URL(string: "https://notfoo.org/")!) && NewsFeed.isOn("foo.org", URL(string: "https://www.foo.org/x")!), "a similar host is not the same site")

    expect(!AppManagement.companion(of: "X").isTracked && AppManagement.companion(of: "X").isUpdatedElsewhere, "a companion is updated by the app it came with")
    expect(FeedDiscovery.contains("LogiPluginService", in: Data("L=\"LogiPluginService\",C=".utf8)), "a name is found as a word in a program")
    expect(!FeedDiscovery.contains("LogiPluginService", in: Data("a=\"LogiPluginServiceUI\"".utf8)), "…and not as the start of a longer one")
}

print("• Apps that belong together")
do {
    // Rules as in the real catalog of 25 December 2026, shortened. Logitech Options' also name
    // Logi Bolt, a product of its own.
    let catalog = try CaskCatalog.parse(Data("""
    [{"token":"logi-options+","name":["Logitech Options+"],"version":"3.0.1033034","url":"https://download01.logi.com/o.zip",
      "artifacts":[{"uninstall":[{"quit":["com.logi.cp-dev-mgr","com.logi.optionsplus"],"delete":["/Applications/logioptionsplus.app"]}]},
                   {"installer":[{"script":{"executable":"i"}}]},
                   {"zap":[{"trash":["~/Library/Preferences/com.logi.optionsplus.plist","~/Library/Preferences/com.logi.pluginservice.plist","~/Library/Preferences/com.logi.sold.plist"]}]}]},
     {"token":"logi-sold","name":["Sold Alone"],"version":"1.0","disabled":true,"url":"https://example.com/s.zip","artifacts":[]},
     {"token":"plain","name":["Plain"],"version":"2.0","url":"https://plain.example/P.zip","homepage":"https://plain.example/",
      "artifacts":[{"app":["Plain.app"]},{"zap":[{"trash":["~/Library/Preferences/example.plain.app.plist","~/Library/Preferences/example.plain.friend.plist"]}]}]}]
    """.utf8))
    let team = "QED4VVPZWA"
    let options = app("logioptionsplus.app", id: "com.logi.optionsplus", version: "3.10.1050079", team: team)
    let service = app("LogiPluginService.app", id: "com.logi.pluginservice", version: "6.5.0.3860", team: team)
    func resolver(_ others: [InstalledApp], made: Bool = true, named: Bool = true, unproven: String? = nil) -> AppResolver {
        AppResolver(hasHomebrew: false, catalog: catalog, caskForApp: [:], outdatedCasks: [:], labels: InstallomatorLoader(),
                    disabled: [.sparkle, .electron, .installomator, .github, .website], installedApps: others,
                    isMade: { path, _ in made && path != unproven }, programNames: { _, _ in named })
    }
    let together = await resolver([options, service]).resolve(service)
    expect(together.record.management == .companion(of: "Logitech Options+") && together.item == nil, "an app another one installed belongs to it (\(together.record.management))")
    check(await resolver([options, service]).resolve(options).record.management != .companion(of: "Logitech Options+"), "…and the other one doesn't belong to itself")

    func refused(_ subject: InstalledApp, _ chain: AppResolver, _ why: String) async {
        if case .companion = await chain.resolve(subject).record.management { check(false, why) } else { check(true, why) }
    }
    await refused(service, resolver([service]), "without the other app installed, nothing brings updates")
    await refused(service, resolver([options, service], made: false), "a team identifier Apple didn't certify is no proof")
    await refused(service, resolver([options, service], named: false), "an app the other's program never names is not its companion")
    var stranger = service; stranger.teamID = "ABCDE12345"
    await refused(stranger, resolver([options, stranger]), "another developer's app is not a companion")
    await refused(app("Other.app", id: "com.logi.other", version: "1", team: team), resolver([options]), "an app the rules don't name is not a companion")
    let sold = app("Sold Alone.app", id: "com.logi.sold", version: "1", team: team)
    await refused(sold, resolver([options, sold]), "a product the catalog knows by itself is not a companion")
    let plain = app("Plain.app", id: "example.plain.app", version: "2.0", team: team)
    let friend = app("Friend.app", id: "example.plain.friend", version: "1", team: team)
    await refused(friend, resolver([plain, friend]), "a single app in an archive brings nothing along")

    // The icon of a launcher that has none.
    var handler = InstalledApp(path: "/Users/x/Applications/Claude Code URL Handler.app", name: "Claude Code URL Handler",
                               bundleID: "com.anthropic.claude-code-url-handler", version: "1.0", teamID: "Q6L2SF6YDW",
                               externalExecutable: "/Users/x/.local/bin/claude")
    handler.hasIcon = false
    let claude = app("Claude.app", id: "com.anthropic.claudefordesktop", version: "20.0", team: "Q6L2SF6YDW")
    // As on a real Mac: the launcher's own bundle doesn't validate, the program it links to does.
    let borrowed = await resolver([claude, handler], unproven: handler.path).resolve(handler).record
    expect(borrowed.iconPath == claude.path && borrowed.management == .helper(of: "claude"), "a launcher without an icon shows the one of the app it is named for")
    check(await resolver([claude, handler], made: false).resolve(handler).record.iconPath == nil, "…only when the same developer made both")
    check(await resolver([claude, handler], unproven: handler.externalExecutable).resolve(handler).record.iconPath == nil, "…which is asked of the program it opens")
    var foreign = claude; foreign.teamID = "ABCDE12345"
    check(await resolver([foreign, handler]).resolve(handler).record.iconPath == nil, "…and never another developer's")
    handler.hasIcon = true
    check(await resolver([claude, handler]).resolve(handler).record.iconPath == nil, "a launcher with an icon keeps it")
} catch {
    failures += 1
    print("  ✗ setup failed: \(error.localizedDescription)")
}

// MARK: - Self-update installer (builds and signs real archives of real app bundles)

print("• Self-update installer")
do {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmu-selfupdate-test-\(UUID().uuidString)")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    /// Builds a minimal, validly ad-hoc-signed app bundle.
    func makeApp(at url: URL, bundleID: String, version: String) async throws {
        let macOS = url.appendingPathComponent("Contents/MacOS")
        try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
        try fm.copyItem(atPath: "/usr/bin/true", toPath: macOS.appendingPathComponent("TrueMacUpdater").path)
        let plist: [String: Any] = [
            "CFBundleIdentifier": bundleID, "CFBundleShortVersionString": version, "CFBundleVersion": "1",
            "CFBundleExecutable": "TrueMacUpdater", "CFBundlePackageType": "APPL",
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: url.appendingPathComponent("Contents/Info.plist"))
        let signed = await Shell.run("/usr/bin/codesign", ["--force", "--sign", "-", url.path])
        if !signed.ok { throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: signed.failureSummary]) }
    }

    /// Builds an archive holding one app, the way a release does, and returns it with its signature.
    func makeArchive(_ name: String, bundleID: String = Engine.bundleID, version: String,
                     key: Curve25519.Signing.PrivateKey) async throws -> (URL, String) {
        let stage = root.appendingPathComponent("stage-\(name)")
        let app = stage.appendingPathComponent("TrueMacUpdater.app")
        try await makeApp(at: app, bundleID: bundleID, version: version)
        let archive = root.appendingPathComponent("\(name).zip")
        let created = await Shell.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", app.path, archive.path], timeout: 120)
        if !created.ok { throw NSError(domain: "test", code: 2, userInfo: [NSLocalizedDescriptionKey: created.failureSummary]) }
        return (archive, try key.signature(for: Data(contentsOf: archive)).base64EncodedString())
    }

    let key = Curve25519.Signing.PrivateKey()
    let publicKey = key.publicKey.rawRepresentation.base64EncodedString()

    // The copy that is "installed": version 1.0.0, in a scratch folder.
    let installed = root.appendingPathComponent("Applications/TrueMacUpdater.app")
    try await makeApp(at: installed, bundleID: Engine.bundleID, version: "1.0.0")
    func installedVersion() -> String? { InstalledApp.read(at: installed.path)?.version }

    func attempt(_ image: URL, _ signature: String, expected: String, publicKey: String = publicKey) async -> String? {
        do {
            try await SelfUpdate.installArchive(
                at: image, signature: signature, expectedVersion: expected, replacing: installed,
                publicKey: publicKey, currentVersion: installedVersion() ?? "0", log: { _ in })
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    let (good, goodSignature) = try await makeArchive("good", version: "2.0.0", key: key)

    // Everything that must be refused, each leaving the installed copy untouched.
    let stranger = try Curve25519.Signing.PrivateKey().signature(for: Data(contentsOf: good)).base64EncodedString()
    check(await attempt(good, stranger, expected: "2.0.0") != nil, "an image signed by someone else is refused")
    check(await attempt(good, "", expected: "2.0.0") != nil, "an image with no signature is refused")
    check(await attempt(good, "not base64!", expected: "2.0.0") != nil, "a garbage signature is refused")
    check(await attempt(good, goodSignature, expected: "2.0.0", publicKey: SelfUpdate.publicKey) != nil,
           "a test-signed image is refused by the real release key")

    let tampered = root.appendingPathComponent("tampered.zip")
    var bytes = try Data(contentsOf: good)
    bytes[bytes.count / 2] ^= 0xFF
    try bytes.write(to: tampered)
    check(await attempt(tampered, goodSignature, expected: "2.0.0") != nil, "a modified image is refused")

    check(await attempt(good, goodSignature, expected: "3.0.0") != nil, "an image that isn't the claimed version is refused")

    let (old, oldSignature) = try await makeArchive("old", version: "0.9.0", key: key)
    check(await attempt(old, oldSignature, expected: "0.9.0") != nil, "a validly signed but older version is refused (no downgrades)")
    let (same, sameSignature) = try await makeArchive("same", version: "1.0.0", key: key)
    check(await attempt(same, sameSignature, expected: "1.0.0") != nil, "the same version is refused")

    let (other, otherSignature) = try await makeArchive("other", bundleID: "com.example.Impostor", version: "2.0.0", key: key)
    check(await attempt(other, otherSignature, expected: "2.0.0") != nil, "a different app is refused, even validly signed")

    expect(installedVersion() == "1.0.0", "after every refusal the installed copy is untouched (got \(installedVersion() ?? "nil"))")

    // And the one that must work.
    let failure = await attempt(good, goodSignature, expected: "2.0.0")
    expect(failure == nil, "a correctly signed newer version installs (\(failure ?? ""))")
    expect(installedVersion() == "2.0.0", "the installed copy is now the new version")
    let intact = await Shell.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", installed.path])
    expect(intact.ok, "the installed copy's code signature is intact")
    let leftovers = (try? fm.contentsOfDirectory(atPath: fm.temporaryDirectory.path))?.filter { $0.hasPrefix("TMU-unpacked-") } ?? []
    expect(leftovers.isEmpty, "no unpacked copies are left behind (\(leftovers.count))")

    // Release metadata.
    func releaseJSON(_ assets: [String]) -> Data {
        let list = assets.map { name in
            #"{"name":"\#(name)","browser_download_url":"https://github.com/o/r/releases/download/v2.0.0/\#(name)"}"#
        }
        return Data(#"{"tag_name":"v2.0.0","html_url":"https://github.com/o/r/releases/tag/v2.0.0","assets":[\#(list.joined(separator: ","))]}"#.utf8)
    }
    expect(SelfUpdate.archiveName(for: "2.0.0") == "TrueMacUpdater-2.0.0.zip", "the archive name is fixed by the version")
    let release = SelfUpdate.parse(releaseJSON(["TrueMacUpdater-2.0.0.zip", "TrueMacUpdater-2.0.0.zip.sig", "notes.pdf"]))
    expect(release?.canInstall == true, "a release with an archive and a signature can be installed")
    expect(release?.archive?.lastPathComponent == "TrueMacUpdater-2.0.0.zip", "the archive is found")
    expect(release?.signature?.lastPathComponent == "TrueMacUpdater-2.0.0.zip.sig", "the signature is found")
    expect(SelfUpdate.parse(releaseJSON(["TrueMacUpdater-2.0.0.zip"]))?.canInstall == false,
           "a release without a signature cannot be installed automatically")
    expect(SelfUpdate.parse(releaseJSON(["Other-2.0.0.zip", "Other-2.0.0.zip.sig"]))?.canInstall == false,
           "an archive with another name is not mistaken for the app")
    expect(SelfUpdate.parse(releaseJSON(["TrueMacUpdater-1.0.0.zip", "TrueMacUpdater-1.0.0.zip.sig"]))?.canInstall == false,
           "an archive named for a different version is ignored")
    expect(SelfUpdate.parse(releaseJSON(["TrueMacUpdater-2.0.0.dmg", "TrueMacUpdater-2.0.0.dmg.sig"]))?.canInstall == false,
           "disk images are not a release format")
    let offsite = Data(#"{"tag_name":"v2.0.0","assets":[{"name":"TrueMacUpdater-2.0.0.zip","browser_download_url":"http://evil.example/TrueMacUpdater-2.0.0.zip"},{"name":"TrueMacUpdater-2.0.0.zip.sig","browser_download_url":"https://github.com/o/r/x.sig"}]}"#.utf8)
    expect(SelfUpdate.parse(offsite)?.archive == nil, "an archive hosted outside GitHub is never used")
} catch {
    failures += 1
    print("  ✗ setup failed: \(error.localizedDescription)")
}

print(failures == 0 ? "\n✓ \(checks) checks passed" : "\n✗ \(failures) of \(checks) checks failed")
exit(failures == 0 ? 0 : 1)
