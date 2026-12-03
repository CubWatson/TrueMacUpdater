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
    feed: String? = nil, key: String? = nil
) -> InstalledApp {
    InstalledApp(
        path: "/Applications/\(file)", name: (file as NSString).deletingPathExtension, bundleID: id,
        version: version, build: build, hasAppStoreReceipt: false,
        sparkleFeed: feed.flatMap(URL.init(string:)), sparklePublicKey: key, hasBuiltInUpdater: false)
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
