import Foundation
import TMUCore

// The `tmu` command: the same engine as the app, for the terminal and for scripts.

let version = Engine.version

enum Style {
    static let enabled = isatty(STDOUT_FILENO) == 1 && ProcessInfo.processInfo.environment["NO_COLOR"] == nil
    static func wrap(_ code: String, _ text: String) -> String { enabled ? "\u{1B}[\(code)m\(text)\u{1B}[0m" : text }
    static func bold(_ t: String) -> String { wrap("1", t) }
    static func dim(_ t: String) -> String { wrap("2", t) }
    static func green(_ t: String) -> String { wrap("32", t) }
    static func yellow(_ t: String) -> String { wrap("33", t) }
    static func red(_ t: String) -> String { wrap("31", t) }
    static func cyan(_ t: String) -> String { wrap("36", t) }
}

func printError(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

func pad(_ text: String, _ width: Int) -> String {
    text.count >= width ? text : text + String(repeating: " ", count: width - text.count)
}

let usage = """
\(Style.bold("tmu")) \(version) — keep every app on this Mac up to date

\(Style.bold("USAGE"))
  tmu [check]              List available updates
  tmu update [name ...]    Install all updates, or only the named ones
  tmu apps                 Show every app and how it gets updates
  tmu ignore <id>          Stop offering an update (ids are shown by `tmu check --ids`)
  tmu unignore <id>        Offer it again
  tmu self-update          Update TrueMacUpdater itself to the latest release

\(Style.bold("OPTIONS"))
  --json          Machine-readable output (check, apps)
  --ids           Show item ids in `check`
  -y, --yes       Don't ask for confirmation before updating
  --include-name-matches
                  Also update apps matched to the Homebrew catalog by name only
  --running <quit|skip|in-place>
                  What to do with apps that are open (default: from settings, initially quit)
  --without <sources>
                  For `check` and `apps` only: leave sources out, to see what a Mac without
                  them would get. Comma-separated: homebrew, mas, sparkle, electron, catalog,
                  installomator, github, website, npm, pnpm
  -h, --help      Show this help
  --version       Show the version

\(Style.dim("Support development: \(Engine.sponsorURL.absoluteString)"))
"""

var arguments = Array(CommandLine.arguments.dropFirst())

func takeFlag(_ names: String...) -> Bool {
    var found = false
    arguments.removeAll { argument in
        if names.contains(argument) { found = true; return true }
        return false
    }
    return found
}

func takeOption(_ name: String) -> String? {
    guard let index = arguments.firstIndex(of: name) else { return nil }
    guard index + 1 < arguments.count else {
        printError("\(name) needs a value.")
        exit(2)
    }
    let value = arguments[index + 1]
    arguments.removeSubrange(index...(index + 1))
    return value
}

if takeFlag("-h", "--help", "help") { print(usage); exit(0) }
if takeFlag("--version") { print(version); exit(0) }

let json = takeFlag("--json")
let showIDs = takeFlag("--ids")
let assumeYes = takeFlag("-y", "--yes")
let includeNameMatches = takeFlag("--include-name-matches")
let runningOption = takeOption("--running")
var withoutSources = Set<Engine.SourceKind>()
if let list = takeOption("--without") {
    for name in list.split(separator: ",") {
        guard let kind = Engine.SourceKind(rawValue: String(name)) else {
            printError("--without doesn't know “\(name)”. Use: \(Engine.SourceKind.allCases.map(\.rawValue).joined(separator: ", ")).")
            exit(2)
        }
        withoutSources.insert(kind)
    }
}

var settings = Settings.load()
if includeNameMatches { settings.includeNameOnlyMatches = true }
if let runningOption {
    switch runningOption {
    case "quit": settings.runningApps = .quitAndReopen
    case "skip": settings.runningApps = .skip
    case "in-place": settings.runningApps = .updateInPlace
    default:
        printError("--running must be quit, skip or in-place.")
        exit(2)
    }
}

let command = arguments.first.map { _ in arguments.removeFirst() } ?? "check"
if let unknown = arguments.first(where: { $0.hasPrefix("-") }) {
    printError("Unknown option \(unknown). Run `tmu --help`.")
    exit(2)
}

func encode<T: Encodable>(_ value: T) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    return String(decoding: (try? encoder.encode(value)) ?? Data("{}".utf8), as: UTF8.self)
}

func runCheck(quiet: Bool) async -> CheckResult {
    let showProgress = !quiet && isatty(STDERR_FILENO) == 1
    return await Engine(disabled: withoutSources).check { source, phase in
        guard showProgress else { return }
        switch phase {
        case .started: printError(Style.dim("  Checking \(source.title)…"))
        case .finished, .failed: break
        }
    }
}

/// What to say when there is nothing to install. "Up to date" is only claimed when every source
/// answered: with one missing, no news isn't good news.
func nothingToInstall(_ result: CheckResult, notices: Int) -> String {
    if !result.isComplete { return Style.yellow("No updates found, but not everything could be checked.") }
    return Style.green(notices > 0 ? "✓ Nothing for TrueMacUpdater to install." : "✓ Everything is up to date.")
}

func printIssues(_ result: CheckResult) {
    for issue in result.issues {
        print(Style.yellow("  ! \(issue.source.title): \(issue.message)"))
        if let suggestion = issue.suggestion { print(Style.dim("    \(suggestion)")) }
    }
}

func printUpdates(_ items: [UpdateItem]) {
    let nameWidth = min(max(items.map(\.name.count).max() ?? 0, 4), 36)
    for source in Source.allCases {
        let group = items.filter { $0.source == source }
        guard !group.isEmpty else { continue }
        print("\n" + Style.bold(source.title))
        for item in group {
            let versions: String
            switch (item.installedVersion, item.availableVersion) {
            case let (from?, to?): versions = "\(from) → \(Style.green(to))"
            case let (nil, to?): versions = Style.green(to)
            default: versions = "update available"
            }
            var line = "  \(pad(item.name, nameWidth))  \(versions)  \(Style.dim(item.method.badge))"
            if showIDs { line += "  \(Style.cyan(item.id))" }
            print(line)
            if let note = item.note { print(Style.dim("  \(pad("", nameWidth))  \(note)")) }
        }
    }
}

/// Newer versions TrueMacUpdater found but can't install: each with where to get it.
func printNotices(_ items: [UpdateItem]) {
    guard !items.isEmpty else { return }
    print("\n" + Style.bold("Newer versions to get yourself") + Style.dim("  (found, but TrueMacUpdater can’t install these)"))
    let nameWidth = min(max(items.map(\.name.count).max() ?? 0, 4), 36)
    for item in items {
        let versions = "\(item.installedVersion ?? "?") → \(Style.green(item.availableVersion ?? "newer"))"
        var line = "  \(pad(item.name, nameWidth))  \(versions)"
        if showIDs { line += "  \(Style.cyan(item.id))" }
        print(line)
        if case .manual(let page) = item.method { print(Style.dim("  \(pad("", nameWidth))  \(page.absoluteString)")) }
    }
}

switch command {
case "check":
    let result = await runCheck(quiet: json)
    if json { print(encode(result)); exit(0) }

    let offered = result.offered(settings)
    let held = result.heldBack(settings)
    let noticeCount = result.notices(settings).count
    if offered.isEmpty {
        print(nothingToInstall(result, notices: noticeCount) + Style.dim(" (\(result.trackedCount) items checked)"))
    } else {
        print(Style.bold("\(offered.count) update\(offered.count == 1 ? "" : "s") available") + Style.dim(" (\(result.trackedCount) items checked)"))
        printUpdates(offered)
        print("\nRun \(Style.bold("tmu update")) to install \(offered.count == 1 ? "it" : "them").")
    }
    if !held.isEmpty {
        print("\n" + Style.dim("Held back (ignored, matched by name only, or a major upgrade). Install one with `tmu update <name>`:"))
        printUpdates(held)
    }
    printNotices(result.notices(settings))
    if !result.issues.isEmpty { print(""); printIssues(result) }
    if let release = await SelfUpdate.newerRelease() {
        print("\n" + Style.cyan("↑ TrueMacUpdater \(release.version) is available (you have \(SelfUpdate.currentVersion))."))
        print(Style.dim("  Install it with `tmu self-update`, or see \(release.page.absoluteString)"))
    }

case "apps":
    let result = await runCheck(quiet: json)
    if json { print(encode(result.apps)); exit(0) }
    let nameWidth = min(max(result.apps.map(\.name.count).max() ?? 0, 4), 36)
    for app in result.apps {
        let status: String
        switch app.status {
        case .upToDate: status = Style.green("up to date")
        case .updateAvailable(let version): status = Style.yellow("update → \(version)")
        case .unknown(let reason): status = Style.dim(reason.isEmpty ? "—" : reason)
        }
        var source = app.management.label
        if case .untracked(let reason) = app.management { source = reason }
        print("  \(pad(app.name, nameWidth))  \(pad(app.version ?? "?", 18))  \(pad(source, 32))  \(status)")
        if let link = app.link, case .updateAvailable = app.status {
            print(Style.dim("  \(pad("", nameWidth))  \(pad("", 18))  \(link.absoluteString)"))
        }
    }
    let tracked = result.apps.filter { $0.management.isTracked }.count
    let checkOnly = result.apps.filter { $0.management.isCheckOnly }.count
    let elsewhere = result.apps.filter { $0.management.isUpdatedElsewhere }.count
    let untracked = result.apps.count - tracked - checkOnly - elsewhere
    var summary = ["\(tracked) tracked"]
    if checkOnly > 0 { summary.append("\(checkOnly) check only") }
    if elsewhere > 0 { summary.append("\(elsewhere) updated by another program") }
    summary.append("\(untracked) not tracked")
    print(Style.dim("\n\(result.apps.count) apps: \(summary.joined(separator: ", "))."))

case "update":
    guard withoutSources.isEmpty else {
        printError("--without is for looking, not installing. Use it with `tmu check` or `tmu apps`.")
        exit(2)
    }
    let result = await runCheck(quiet: false)
    var targets = result.offered(settings)
    if !arguments.isEmpty {
        let wanted = arguments.map { $0.lowercased() }
        // Naming an item explicitly overrides the ignore list and the name-match preference.
        targets = result.updates.filter { wanted.contains($0.name.lowercased()) || wanted.contains($0.id.lowercased()) }
        let matched = Set(targets.flatMap { [$0.name.lowercased(), $0.id.lowercased()] })
        let missing = wanted.filter { !matched.contains($0) }
        if !missing.isEmpty {
            printError("No update available for: \(missing.joined(separator: ", "))")
            exit(1)
        }
    }
    printIssues(result)
    // A named notice can't be installed: say where the new version is, and install the rest.
    let namedNotices = targets.filter(\.method.isManual)
    targets.removeAll(where: \.method.isManual)
    guard !targets.isEmpty else {
        let notices = namedNotices.isEmpty ? result.notices(settings) : namedNotices
        print(nothingToInstall(result, notices: notices.count))
        printNotices(notices)
        exit(0)
    }
    printNotices(namedNotices)

    print(Style.bold("\(targets.count) update\(targets.count == 1 ? "" : "s") to install"))
    printUpdates(targets)
    let open = targets.filter {
        !$0.method.isHandOff && $0.appPath != nil
            && RunningApps.isRunning(bundleID: $0.bundleID) && !RunningApps.isHost(bundleID: $0.bundleID)
    }
    if !open.isEmpty {
        let names = open.map(\.name).joined(separator: ", ")
        switch settings.runningApps {
        case .quitAndReopen: print(Style.yellow("\nOpen now, and will be quit and reopened: \(names)"))
        case .skip: print(Style.yellow("\nOpen now, and will be skipped: \(names)"))
        case .updateInPlace: print(Style.dim("\nOpen now; the new version loads next time you open them: \(names)"))
        }
    }
    if !assumeYes {
        print("\nInstall? [Y/n] ", terminator: "")
        let answer = (readLine() ?? "n").trimmingCharacters(in: .whitespaces).lowercased()
        guard answer.isEmpty || answer == "y" || answer == "yes" else {
            print("Nothing was changed.")
            exit(0)
        }
    }
    print("")

    final class Tally: @unchecked Sendable {
        let lock = NSLock()
        var failures: [(String, String)] = []
        var succeeded = 0
    }
    let tally = Tally()
    let names = Dictionary(targets.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })

    // Ask for the password once, in the terminal, if anything needs it. Without a terminal the
    // engine falls back to a system dialog.
    var credentials: AdminPassword?
    if targets.contains(where: \.method.needsAdministrator), isatty(STDIN_FILENO) == 1 {
        for attempt in 1...3 {
            guard let typed = getpass("Mac password (needed for App Store and system updates): ") else { break }
            let candidate = AdminPassword(String(cString: typed))
            if await candidate?.verify() == true {
                credentials = candidate
                break
            }
            candidate?.invalidate()
            print(Style.red(attempt < 3 ? "That password didn’t work. Try again." : "That password didn’t work."))
        }
        guard credentials != nil else {
            printError("Nothing was changed.")
            exit(1)
        }
        print("")
    }
    await Engine().update(targets, runningApps: settings.runningApps, credentials: credentials) { event in
        switch event {
        case .started(let id):
            print(Style.bold("→ \(names[id] ?? id)"))
        case .log(_, let line):
            print(Style.dim("    \(line)"))
        case .finished(let id, let outcome):
            let name = names[id] ?? id
            tally.lock.lock(); defer { tally.lock.unlock() }
            switch outcome {
            case .updated(let version):
                tally.succeeded += 1
                print(Style.green("  ✓ \(name)\(version.map { " \($0)" } ?? "") installed"))
            case .handedOff(let message):
                tally.succeeded += 1
                print(Style.cyan("  ↗ \(name): \(message)"))
            case .skipped(let reason):
                tally.failures.append((name, reason))
                print(Style.yellow("  – \(name) skipped: \(reason)"))
            case .failed(let reason):
                tally.failures.append((name, reason))
                print(Style.red("  ✗ \(name) failed: \(reason)"))
            }
        }
    }

    // Here, not in a `defer`: `exit` below would skip one, and leave the password's pipe behind.
    credentials?.invalidate()

    print("")
    if tally.failures.isEmpty {
        print(Style.green("✓ All \(tally.succeeded) update\(tally.succeeded == 1 ? "" : "s") installed."))
    } else {
        print(Style.bold("\(tally.succeeded) installed, \(tally.failures.count) not installed:"))
        for (name, reason) in tally.failures { print("  \(name): \(reason)") }
        exit(1)
    }

case "self-update":
    guard let release = await SelfUpdate.latestRelease() else {
        printError("Couldn’t find out the latest version: GitHub didn’t answer. You have \(SelfUpdate.currentVersion).")
        exit(1)
    }
    guard Version(release.version) > Version(SelfUpdate.currentVersion) else {
        print(Style.green("✓ TrueMacUpdater \(SelfUpdate.currentVersion) is the latest version."))
        exit(0)
    }
    guard release.canInstall, let appURL = SelfUpdate.installedAppURL else {
        print("TrueMacUpdater \(release.version) is available, but this copy can’t install it automatically.")
        print("Get it from \(release.page.absoluteString)")
        exit(1)
    }
    if RunningApps.isRunning(bundleID: Engine.bundleID) {
        printError("TrueMacUpdater is open. Quit it first, or update from its window.")
        exit(1)
    }
    print(Style.bold("Updating TrueMacUpdater \(SelfUpdate.currentVersion) → \(release.version)"))
    do {
        try await SelfUpdate.install(release, replacing: appURL) { print(Style.dim("  \($0)")) }
        print(Style.green("✓ TrueMacUpdater \(release.version) installed."))
    } catch {
        printError(Style.red("✗ \(error.localizedDescription)"))
        exit(1)
    }

case "ignore", "unignore":
    guard let id = arguments.first else {
        printError("Usage: tmu \(command) <id>   (see ids with `tmu check --ids`)")
        exit(2)
    }
    var stored = Settings.load()
    if command == "ignore" { stored.ignored.insert(id) } else { stored.ignored.remove(id) }
    stored.save()
    print(command == "ignore" ? "Ignoring \(id)." : "No longer ignoring \(id).")

default:
    printError("Unknown command “\(command)”. Run `tmu --help`.")
    exit(2)
}
