import AppKit
import Foundation

/// Finds every available update, and installs the ones it is asked to.
///
/// Both front ends (the app and the `tmu` command) drive this type and nothing else.
public struct Engine: Sendable {
    public static let bundleID = "io.github.cubwatson.TrueMacUpdater"

    /// The token of the Homebrew cask that installs TrueMacUpdater (this repository is its own tap, cubwatson/truemacupdater).
    public static let caskToken = "truemacupdater"

    /// True for TrueMacUpdater's own cask, however Homebrew names it ("truemacupdater" or the
    /// fully qualified "cubwatson/truemacupdater/truemacupdater").
    static func isOwnCask(_ name: String) -> Bool {
        name.lowercased().split(separator: "/").last.map(String.init) == caskToken
    }

    /// Where people can support the project. Shown in the app, the CLI help and the README.
    public static let sponsorURL = URL(string: "https://github.com/sponsors/CubWatson")!

    /// The project's home page.
    public static let homepageURL = URL(string: "https://github.com/CubWatson/TrueMacUpdater")!

    /// The single source of the version number. `Scripts/build-app.sh` stamps it into the app's
    /// Info.plist, and the command-line tool prints it.
    public static let version = "1.2.2"

    public init() {}

    // MARK: - Checking

    private struct Partial: Sendable {
        var updates: [UpdateItem] = []
        var apps: [AppRecord] = []
        var issues: [SourceIssue] = []
        var counts: [String: Int] = [:]
    }

    /// Checks every source at once. One source failing never hides the others: failures come back
    /// as `issues` alongside whatever the other sources found.
    ///
    /// - Parameter partial: Called each time a source finishes, with everything found so far, so a
    ///   slow source (macOS can take a while to answer) doesn't hold back the rest.
    public func check(
        progress: @escaping @Sendable (Source, CheckPhase) -> Void = { _, _ in },
        partial: @escaping @Sendable (CheckResult) -> Void = { _ in }
    ) async -> CheckResult {
        let apps = AppScanner.scan().filter { $0.bundleID != Self.bundleID }
        let started = Date()

        return await withTaskGroup(of: Partial.self) { group in
            group.addTask { await checkSystem(progress) }
            group.addTask { await checkAppStore(apps.filter(\.hasAppStoreReceipt), progress) }
            group.addTask { await checkHomebrewAndApps(apps.filter { !$0.hasAppStoreReceipt }, progress) }
            group.addTask { await checkNpm(progress) }

            var parts: [Partial] = []
            var result = Self.merge(parts, date: started)
            for await part in group {
                parts.append(part)
                result = Self.merge(parts, date: Date())
                partial(result)
            }
            return result
        }
    }

    private static func merge(_ parts: [Partial], date: Date) -> CheckResult {
        CheckResult(
            date: date,
            updates: parts.flatMap(\.updates).sorted(by: displayOrder),
            apps: parts.flatMap(\.apps).sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            },
            issues: parts.flatMap(\.issues),
            checkedCounts: parts.reduce(into: [:]) { $0.merge($1.counts) { $0 + $1 } }
        )
    }

    private static func displayOrder(_ a: UpdateItem, _ b: UpdateItem) -> Bool {
        let order = Source.allCases
        let (ia, ib) = (order.firstIndex(of: a.source)!, order.firstIndex(of: b.source)!)
        if ia != ib { return ia < ib }
        return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
    }

    private func checkSystem(_ progress: @Sendable (Source, CheckPhase) -> Void) async -> Partial {
        progress(.system, .started)
        var partial = Partial()
        partial.counts[Source.system.rawValue] = 1
        do {
            for update in try await SystemUpdates.pending() {
                partial.updates.append(UpdateItem(
                    id: "system:\(update.label)",
                    name: update.title,
                    source: .system,
                    installedVersion: nil,
                    availableVersion: update.version,
                    method: update.needsRestart ? .systemSettings : .softwareUpdate(label: update.label),
                    needsRestart: update.needsRestart,
                    note: update.needsRestart ? "Needs a restart, so it installs from System Settings." : nil
                ))
            }
            progress(.system, .finished(updates: partial.updates.count))
        } catch {
            partial.issues.append(SourceIssue(source: .system, message: error.localizedDescription))
            progress(.system, .failed(error.localizedDescription))
        }
        return partial
    }

    private func checkAppStore(
        _ apps: [InstalledApp], _ progress: @Sendable (Source, CheckPhase) -> Void
    ) async -> Partial {
        var partial = Partial()
        guard !apps.isEmpty else { return partial }
        progress(.appStore, .started)
        partial.counts[Source.appStore.rawValue] = apps.count

        func records(_ status: AppStatus, pending: [AppStore.Pending] = []) -> [AppRecord] {
            apps.map { app in
                let match = pending.first { $0.bundleID == app.bundleID || $0.path == app.path }
                let appStatus = match.map { AppStatus.updateAvailable(version: $0.available ?? "newer") } ?? status
                return AppRecord(path: app.path, name: app.name, bundleID: app.bundleID,
                                 version: app.version, management: .appStore, status: appStatus)
            }
        }

        guard let store = AppStore.locate() else {
            let message = "App Store apps can't be checked without the “mas” tool."
            partial.issues.append(SourceIssue(
                source: .appStore, message: message,
                suggestion: "Install it with: brew install mas"))
            partial.apps = records(.unknown(reason: "Needs the mas tool"))
            progress(.appStore, .failed(message))
            return partial
        }

        do {
            let pending = try await store.outdated()
            for update in pending {
                let app = apps.first { $0.bundleID == update.bundleID || $0.path == update.path }
                partial.updates.append(UpdateItem(
                    id: "mas:\(update.appID)",
                    name: app?.name ?? update.name,
                    source: .appStore,
                    installedVersion: app?.version ?? update.installed,
                    availableVersion: update.available,
                    method: .appStore(appID: update.appID),
                    appPath: app?.path ?? update.path,
                    bundleID: app?.bundleID ?? update.bundleID
                ))
            }
            partial.apps = records(.upToDate, pending: pending)
            progress(.appStore, .finished(updates: pending.count))
        } catch {
            partial.issues.append(SourceIssue(source: .appStore, message: error.localizedDescription))
            partial.apps = records(.unknown(reason: "The App Store check failed"))
            progress(.appStore, .failed(error.localizedDescription))
        }
        return partial
    }

    /// Homebrew formulae and casks, plus every app that did not come from the App Store. These are
    /// handled together because Homebrew's catalog is also how hand-installed apps are identified.
    private func checkHomebrewAndApps(
        _ apps: [InstalledApp], _ progress: @escaping @Sendable (Source, CheckPhase) -> Void
    ) async -> Partial {
        var partial = Partial()
        progress(.application, .started)

        let brew = Homebrew.locate()
        var outdated = Homebrew.Outdated(formulae: [], casks: [])
        var installedCasks: [String] = []
        var brewFailed = false

        async let catalogLoad = Self.loadCatalog()

        if let brew {
            progress(.homebrew, .started)
            let refresh = await brew.refresh()
            if !refresh.ok {
                partial.issues.append(SourceIssue(
                    source: .homebrew,
                    message: "Homebrew couldn't refresh its package list, so results may be slightly out of date.",
                    suggestion: refresh.failureSummary))
            }
            do {
                outdated = try await brew.outdated()
                installedCasks = await brew.installedCasks()
                partial.counts[Source.homebrew.rawValue] = await brew.installedFormulae().count
            } catch {
                brewFailed = true
                partial.issues.append(SourceIssue(source: .homebrew, message: error.localizedDescription))
                progress(.homebrew, .failed(error.localizedDescription))
            }
        } else {
            partial.issues.append(SourceIssue(
                source: .homebrew,
                message: "Homebrew isn't installed, so apps you installed by hand can only be updated when they publish their own update feed.",
                suggestion: "Install Homebrew from https://brew.sh"))
        }

        var catalog: CaskCatalog?
        switch await catalogLoad {
        case .success(let loaded): catalog = loaded
        case .failure(let error):
            partial.issues.append(SourceIssue(source: .application, message: error.localizedDescription))
        }

        // Formulae.
        for formula in outdated.formulae where !formula.pinned {
            partial.updates.append(UpdateItem(
                id: "formula:\(formula.name)", name: formula.name, source: .homebrew,
                installedVersion: formula.installed, availableVersion: formula.current,
                method: .brewFormula(name: formula.name)))
        }
        if brew != nil, !brewFailed {
            progress(.homebrew, .finished(updates: partial.updates.count))
        }

        // Which app on disk belongs to which Homebrew-installed cask.
        var caskForApp: [String: String] = [:]          // lower-cased file name -> token
        for token in installedCasks {
            for appName in catalog?.cask(token)?.appNames ?? [] { caskForApp[appName.lowercased()] = token }
        }
        // TrueMacUpdater's own cask is left out: it updates itself through SelfUpdate, and having
        // Homebrew replace the app while it is running the update would be a second, worse path.
        let outdatedCasks = Dictionary(
            outdated.casks.filter { !Self.isOwnCask($0.name) }.map { ($0.name, $0) },
            uniquingKeysWith: { a, _ in a })
        var casksWithApp = Set<String>()
        var sparkleCandidates: [InstalledApp] = []

        /// Records what the catalog says about a hand-installed app. Returns false when the catalog
        /// has no version to compare against.
        func applyCatalog(_ app: InstalledApp, _ match: CaskCatalog.Match) -> Bool {
            guard let outdated = CaskCatalog.isOutdated(app: app, cask: match.cask) else { return false }
            let management = AppManagement.catalog(token: match.cask.token, confidence: match.confidence)
            var status = AppStatus.upToDate
            if outdated {
                let available = match.cask.comparableVersion
                status = .updateAvailable(version: available)
                partial.updates.append(UpdateItem(
                    id: "app:\(app.bundleID ?? app.path)", name: app.name, source: .application,
                    installedVersion: app.version, availableVersion: available,
                    method: .brewAdopt(token: match.cask.token), appPath: app.path, bundleID: app.bundleID,
                    confidence: match.confidence, homepage: match.cask.homepage,
                    note: match.confidence == .nameOnly
                        ? "Matched to Homebrew’s “\(match.cask.token)” by name only. Check it’s the same app before updating."
                        : nil))
            }
            partial.apps.append(AppRecord(path: app.path, name: app.name, bundleID: app.bundleID,
                                          version: app.version, management: management, status: status))
            return true
        }

        for app in apps {
            func record(_ management: AppManagement, _ status: AppStatus) {
                partial.apps.append(AppRecord(path: app.path, name: app.name, bundleID: app.bundleID,
                                              version: app.version, management: management, status: status))
            }
            let itemID = "app:\(app.bundleID ?? app.path)"

            if app.isSystemApp {
                record(.system, .upToDate)
                continue
            }

            // Installed through Homebrew.
            if let token = caskForApp[app.fileName.lowercased()] {
                casksWithApp.insert(token)
                let info = catalog?.cask(token)
                guard let entry = outdatedCasks[token] else {
                    record(.homebrew(token: token), .upToDate)
                    continue
                }
                let available = Self.visibleVersion(entry.current)
                // The app may have updated itself since Homebrew last looked.
                if let installed = app.version, Version(installed).isComparable, Version(installed) >= Version(available) {
                    record(.homebrew(token: token), .upToDate)
                    continue
                }
                partial.updates.append(UpdateItem(
                    id: itemID, name: app.name, source: .application,
                    installedVersion: app.version, availableVersion: available,
                    method: .brewCask(token: token), appPath: app.path, bundleID: app.bundleID,
                    homepage: info?.homepage))
                record(.homebrew(token: token), .updateAvailable(version: available))
                continue
            }

            // Installed by hand. The app's own update feed is the first choice; Homebrew's catalog
            // covers everything without one.
            if app.sparkleFeed != nil {
                sparkleCandidates.append(app)
                continue
            }
            if brew != nil, let match = catalog?.match(app) {
                if !applyCatalog(app, match) {
                    record(.catalog(token: match.cask.token, confidence: match.confidence),
                           .unknown(reason: "Its version can’t be compared"))
                }
                continue
            }
            record(.untracked(reason: app.hasBuiltInUpdater
                ? "Updates itself; it has no public update feed"
                : "No known update source"), .unknown(reason: ""))
        }

        // Homebrew casks that aren't a single app in /Applications (fonts, drivers, third-party taps).
        for (token, entry) in outdatedCasks where !casksWithApp.contains(token) {
            partial.updates.append(UpdateItem(
                id: "cask:\(token)", name: catalog?.cask(token)?.displayName ?? token, source: .application,
                installedVersion: Self.visibleVersion(entry.installed),
                availableVersion: Self.visibleVersion(entry.current),
                method: .brewCask(token: token), homepage: catalog?.cask(token)?.homepage))
        }

        // Apps with their own Sparkle feed, checked in parallel.
        await withTaskGroup(of: (InstalledApp, Result<SparkleUpdate?, Error>).self) { group in
            for app in sparkleCandidates {
                group.addTask {
                    do { return (app, .success(try await Sparkle.check(app))) }
                    catch { return (app, .failure(error)) }
                }
            }
            for await (app, result) in group {
                let match = brew != nil ? catalog?.match(app) : nil
                func record(_ status: AppStatus) {
                    partial.apps.append(AppRecord(path: app.path, name: app.name, bundleID: app.bundleID,
                                                  version: app.version, management: .sparkle, status: status))
                }
                switch result {
                case .success(let update?):
                    partial.updates.append(UpdateItem(
                        id: "app:\(app.bundleID ?? app.path)", name: app.name, source: .application,
                        installedVersion: app.version, availableVersion: update.shortVersion,
                        method: .sparkle(update), appPath: app.path, bundleID: app.bundleID,
                        homepage: match?.cask.homepage,
                        fallbackCask: match?.confidence == .verified ? match?.cask.token : nil))
                    record(.updateAvailable(version: update.shortVersion))
                case .success(nil):
                    // A feed can go stale when a developer moves it. If Homebrew positively knows a
                    // newer version of this exact app, offer that instead.
                    if let match, match.confidence == .verified,
                       CaskCatalog.isOutdated(app: app, cask: match.cask) == true {
                        _ = applyCatalog(app, match)
                    } else {
                        record(.upToDate)
                    }
                case .failure(let error):
                    if let match, applyCatalog(app, match) { break }
                    record(.unknown(reason: "Its update feed couldn’t be read (\(error.localizedDescription))"))
                }
            }
        }

        partial.counts[Source.application.rawValue] = partial.apps.filter { $0.management.isTracked }.count
        progress(.application, .finished(updates: partial.updates.filter { $0.source == .application }.count))
        return partial
    }

    private static func loadCatalog() async -> Result<CaskCatalog, Error> {
        do { return .success(try await CaskCatalog.load()) } catch { return .failure(error) }
    }

    /// `5.4.0,30093` -> `5.4.0`
    private static func visibleVersion(_ version: String) -> String {
        String(version.split(separator: ",", maxSplits: 1).first ?? Substring(version))
    }

    private func checkNpm(_ progress: @Sendable (Source, CheckPhase) -> Void) async -> Partial {
        var partial = Partial()
        guard let npm = Npm.locate() else { return partial }
        progress(.npm, .started)
        do {
            async let count = npm.globalPackageCount()
            for update in try await npm.outdated() {
                partial.updates.append(UpdateItem(
                    id: "npm:\(update.package)", name: update.package, source: .npm,
                    installedVersion: update.installed, availableVersion: update.latest,
                    method: .npm(package: update.package)))
            }
            partial.counts[Source.npm.rawValue] = await count
            progress(.npm, .finished(updates: partial.updates.count))
        } catch {
            partial.issues.append(SourceIssue(source: .npm, message: error.localizedDescription))
            progress(.npm, .failed(error.localizedDescription))
        }
        return partial
    }

    // MARK: - Updating

    /// Installs `items` one after another (package managers don't tolerate being run in parallel),
    /// reporting progress through `events`. Never throws: every item ends with a `.finished` event.
    ///
    /// - Parameters:
    ///   - credentials: The administrator password, already collected and verified by the front
    ///     end. When nil, anything that needs it falls back to a system password dialog.
    ///   - shouldStop: Polled between items. Once it returns true the item in progress is allowed
    ///     to finish (interrupting an installer half-way is how apps get broken) and the rest are
    ///     reported as skipped.
    public func update(
        _ items: [UpdateItem],
        runningApps policy: RunningAppPolicy,
        credentials: AdminPassword? = nil,
        shouldStop: @escaping @Sendable () -> Bool = { Task.isCancelled },
        events: @escaping @Sendable (UpdateEvent) -> Void
    ) async {
        func rank(_ method: UpdateMethod) -> Int {
            switch method {
            case .brewFormula: return 0
            case .npm: return 1
            case .brewCask, .brewAdopt, .sparkle: return 2
            case .appStore: return 3
            case .softwareUpdate: return 4
            case .systemSettings: return 5
            }
        }
        let ordered = items.enumerated()
            .sorted { (rank($0.element.method), $0.offset) < (rank($1.element.method), $1.offset) }
            .map(\.element)

        var systemBatch: [(UpdateItem, String)] = []
        var handoffs: [UpdateItem] = []

        for item in ordered {
            if shouldStop() {
                events(.finished(id: item.id, outcome: .skipped("Stopped before this update started.")))
                continue
            }
            switch item.method {
            case .softwareUpdate(let label): systemBatch.append((item, label))
            case .systemSettings: handoffs.append(item)
            default: await updateSingle(item, policy: policy, credentials: credentials, events: events)
            }
        }

        if shouldStop() {
            for item in systemBatch.map(\.0) + handoffs {
                events(.finished(id: item.id, outcome: .skipped("Stopped before this update started.")))
            }
            return
        }
        if !systemBatch.isEmpty { await updateSystem(systemBatch, credentials: credentials, events: events) }

        if !handoffs.isEmpty {
            await MainActor.run { _ = NSWorkspace.shared.open(SystemUpdates.settingsURL) }
            for item in handoffs {
                events(.started(id: item.id))
                events(.finished(id: item.id, outcome: .handedOff("Opened Software Update. Install and restart from there.")))
            }
        }
    }

    /// Updates one item, dealing with the app being open first. App Store apps go through here
    /// too, so the open-app policy means the same thing for every kind of app.
    private func updateSingle(
        _ item: UpdateItem, policy: RunningAppPolicy, credentials: AdminPassword?,
        events: @escaping @Sendable (UpdateEvent) -> Void
    ) async {
        events(.started(id: item.id))
        let log: @Sendable (String) -> Void = { events(.log(id: item.id, line: $0)) }

        var reopen = false
        if item.appPath != nil, RunningApps.isRunning(bundleID: item.bundleID) {
            if RunningApps.isHost(bundleID: item.bundleID) {
                events(.finished(id: item.id, outcome: .skipped(
                    "TrueMacUpdater is running from inside \(item.name). Quit it, or run the update from the TrueMacUpdater app.")))
                return
            }
            switch policy {
            case .skip:
                events(.finished(id: item.id, outcome: .skipped("\(item.name) is open.")))
                return
            case .quitAndReopen:
                log("Quitting \(item.name)…")
                guard await RunningApps.quit(bundleID: item.bundleID) else {
                    events(.finished(id: item.id, outcome: .skipped(
                        "\(item.name) didn’t quit. It may be waiting for you to save something.")))
                    return
                }
                reopen = true
            case .updateInPlace:
                break
            }
        }

        let outcome = await install(item, credentials: credentials, log: log)

        if reopen, let path = item.appPath, FileManager.default.fileExists(atPath: path) {
            log("Reopening \(item.name)…")
            await RunningApps.reopen(path: path)
        }
        events(.finished(id: item.id, outcome: outcome))
    }

    private func install(
        _ item: UpdateItem, credentials: AdminPassword?, log: @escaping @Sendable (String) -> Void
    ) async -> UpdateOutcome {
        func diskVersion() -> String? {
            item.appPath.flatMap(InstalledApp.read(at:))?.version ?? item.availableVersion
        }
        func outcome(of result: ShellResult, version: String?) -> UpdateOutcome {
            if result.ok { return .updated(newVersion: version) }
            if Askpass.wasCancelled(result) { return .failed("The password prompt was cancelled.") }
            return .failed(result.failureSummary)
        }
        /// Homebrew marks everything it installs as freshly downloaded, which makes macOS ask
        /// "are you sure you want to open it?" again after every update.
        func caskOutcome(of result: ShellResult) async -> UpdateOutcome {
            if result.ok, let path = item.appPath, await Gatekeeper.clearDownloadFlagIfTrusted(path) {
                log("Verified by Gatekeeper; cleared the “downloaded from the internet” flag.")
            }
            return outcome(of: result, version: diskVersion())
        }
        let askpass = Askpass.environment(reason: "update \(item.name)", credentials: credentials)

        switch item.method {
        case .brewFormula(let name):
            guard let brew = Homebrew.locate() else { return .failed("Homebrew is no longer installed.") }
            return outcome(of: await brew.upgradeFormula(name, onLine: log), version: item.availableVersion)

        case .brewCask(let token):
            guard let brew = Homebrew.locate() else { return .failed("Homebrew is no longer installed.") }
            return await caskOutcome(of: await brew.upgradeCask(token, askpass: askpass, onLine: log))

        case .brewAdopt(let token):
            guard let brew = Homebrew.locate() else { return .failed("Homebrew is no longer installed.") }
            return await caskOutcome(of: await brew.adoptCask(token, askpass: askpass, onLine: log))

        case .sparkle(let update):
            guard let path = item.appPath, let app = InstalledApp.read(at: path) else {
                return .failed("\(item.name) is no longer installed.")
            }
            do {
                try await Sparkle.install(update, over: app, log: log)
                return .updated(newVersion: diskVersion())
            } catch {
                // The app's own download couldn't be used (for example it is an installer package).
                // Homebrew knows how to install this same app, so let it.
                guard let token = item.fallbackCask, let brew = Homebrew.locate() else {
                    return .failed(error.localizedDescription)
                }
                log(error.localizedDescription)
                log("Installing through Homebrew instead…")
                return await caskOutcome(of: await brew.adoptCask(token, askpass: askpass, onLine: log))
            }

        case .npm(let package):
            guard let npm = Npm.locate() else { return .failed("npm is no longer installed.") }
            return outcome(of: await npm.update(package, onLine: log), version: item.availableVersion)

        case .appStore(let appID):
            guard let store = AppStore.locate() else { return .failed("The mas tool is no longer installed.") }
            let result = await store.update(appID: appID, askpass: askpass, onLine: log)
            // mas can exit 0 without installing anything, so the version on disk is the judge.
            let now = item.appPath.flatMap(InstalledApp.read(at:))?.version
            if let now, let before = item.installedVersion, Version(now) > Version(before) {
                return .updated(newVersion: now)
            }
            if Askpass.wasCancelled(result) { return .failed("The password prompt was cancelled.") }
            if !result.ok {
                return .failed(AppStore.wasCancelledDownload(result)
                    ? "The App Store cancelled this download twice. Install it from the App Store’s Updates page instead."
                    : result.failureSummary)
            }
            return item.appPath == nil
                ? .updated(newVersion: item.availableVersion)
                : .failed("The App Store didn’t install this update. Open the App Store to see why.")

        case .softwareUpdate, .systemSettings:
            return .failed("Internal error: this update is installed as part of a batch.")
        }
    }

    /// System updates install in one `softwareupdate` run.
    private func updateSystem(
        _ batch: [(UpdateItem, String)], credentials: AdminPassword?,
        events: @escaping @Sendable (UpdateEvent) -> Void
    ) async {
        batch.forEach { events(.started(id: $0.0.id)) }
        let names = batch.count == 1 ? batch[0].0.name : "\(batch.count) system updates"
        let result = await SystemUpdates.install(
            labels: batch.map(\.1),
            askpass: Askpass.environment(reason: "install \(names)", credentials: credentials),
            onLine: { events(.log(id: batch.count == 1 ? batch[0].0.id : nil, line: $0)) })

        let outcome: UpdateOutcome
        if result.ok { outcome = .updated(newVersion: nil) }
        else if Askpass.wasCancelled(result) { outcome = .failed("The password prompt was cancelled.") }
        else { outcome = .failed(result.failureSummary) }
        batch.forEach { events(.finished(id: $0.0.id, outcome: outcome)) }
    }
}

public extension CheckResult {
    /// Updates to offer, after applying the person's preferences.
    func offered(_ settings: Settings) -> [UpdateItem] {
        updates.filter { item in
            !settings.ignored.contains(item.id)
                && (item.confidence == .verified || settings.includeNameOnlyMatches)
        }
    }

    /// Updates that exist but are held back by a preference.
    func heldBack(_ settings: Settings) -> [UpdateItem] {
        let offeredIDs = Set(offered(settings).map(\.id))
        return updates.filter { !offeredIDs.contains($0.id) }
    }
}
