import AppKit
import Foundation

/// Finds every available update, and installs the ones it is asked to.
///
/// Both front ends (the app and the `tmu` command) drive this type and nothing else.
public struct Engine: Sendable {
    public static let bundleID = "io.github.cubwatson.TrueMacUpdater"

    /// The token of the Homebrew cask that installs TrueMacUpdater (this repository is its own tap, cubwatson/tmu).
    public static let caskToken = "truemacupdater"

    /// True for TrueMacUpdater's own cask, however Homebrew names it ("truemacupdater" or the
    /// fully qualified "cubwatson/tmu/truemacupdater").
    static func isOwnCask(_ name: String) -> Bool {
        name.lowercased().split(separator: "/").last.map(String.init) == caskToken
    }

    /// Where people can support the project. Shown in the app, the CLI help and the README.
    public static let sponsorURL = URL(string: "https://github.com/sponsors/CubWatson")!

    /// The project's home page.
    public static let homepageURL = URL(string: "https://github.com/CubWatson/TrueMacUpdater")!

    /// The single source of the version number. `Scripts/build-app.sh` stamps it into the app's
    /// Info.plist, and the command-line tool prints it.
    public static let version = "1.5.1"

    /// The places an app's updates can come from that can be switched off.
    public enum SourceKind: String, CaseIterable, Sendable {
        case homebrew, mas, sparkle, electron, catalog, installomator, github, website, npm, pnpm
    }

    /// The folders scanned for apps. Tests point this at a scratch folder.
    public var roots: [String]

    /// Sources to leave out. Empty in normal use. Tests use it to see what a Mac without
    /// Homebrew or `mas` would get, and to exercise one source at a time on a real app.
    public var disabled: Set<SourceKind>

    /// What was installed before, so a finished update isn't offered again. Tests use their own.
    var installs = LookupCache.installs

    public init(roots: [String] = AppScanner.defaultRoots, disabled: Set<SourceKind> = []) {
        self.roots = roots
        self.disabled = disabled
    }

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
        let apps = AppScanner.scan(roots: roots).filter { $0.bundleID != Self.bundleID }
        let started = Date()

        return await withTaskGroup(of: Partial.self) { group in
            group.addTask { await checkSystem(progress) }
            group.addTask { await checkAppStore(apps.filter(\.hasAppStoreReceipt), progress) }
            group.addTask { await checkHomebrewAndApps(apps.filter { !$0.hasAppStoreReceipt }, allApps: apps, progress) }
            group.addTask { await checkNpm(progress) }
            group.addTask { await checkPnpm(progress) }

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

        func records(_ status: AppStatus, pending: [AppStore.Pending] = [], of apps: [InstalledApp]) -> [AppRecord] {
            apps.map { app in
                let match = pending.first { $0.bundleID == app.bundleID || $0.path == app.path }
                let appStatus = match.map { AppStatus.updateAvailable(version: $0.available ?? "newer") } ?? status
                return AppRecord(path: app.path, name: app.name, bundleID: app.bundleID,
                                 version: app.version, management: .appStore, status: appStatus)
            }
        }

        guard !disabled.contains(.mas), let store = AppStore.locate() else {
            return await checkAppStoreCatalog(apps, partial, progress)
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
            // mas is for Mac apps. An iPhone or iPad app it says nothing about isn't known to be
            // current, so those are looked up in Apple's catalog instead.
            let unanswered = apps.filter { app in
                app.isMobileApp && !pending.contains { $0.bundleID == app.bundleID || $0.path == app.path }
            }
            partial.apps = records(.upToDate, pending: pending, of: apps.filter { app in !unanswered.contains { $0.path == app.path } })
            if !unanswered.isEmpty { return await checkAppStoreCatalog(unanswered, partial, progress) }
            progress(.appStore, .finished(updates: pending.count))
        } catch {
            partial.issues.append(SourceIssue(source: .appStore, message: error.localizedDescription))
            partial.apps = records(.unknown(reason: "The App Store check failed"), of: apps)
            progress(.appStore, .failed(error.localizedDescription))
        }
        return partial
    }

    /// App Store apps without the `mas` tool: versions come from Apple's public catalog, and an
    /// update is handed to the App Store to install (nothing else is allowed to install one).
    private func checkAppStoreCatalog(
        _ apps: [InstalledApp], _ start: Partial, _ progress: @Sendable (Source, CheckPhase) -> Void
    ) async -> Partial {
        var partial = start
        func record(_ app: InstalledApp, _ status: AppStatus) {
            partial.apps.append(AppRecord(path: app.path, name: app.name, bundleID: app.bundleID,
                                          version: app.version, management: .appStore, status: status))
        }
        do {
            let entries = try await AppStoreLookup.lookup(bundleIDs: apps.compactMap(\.bundleID))
            let byID = Dictionary(entries.map { ($0.bundleID.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
            let system = Version(Sparkle.currentSystemVersion())
            for app in apps {
                guard let entry = app.bundleID.flatMap({ byID[$0.lowercased()] }) else {
                    record(app, .unknown(reason: "Not listed in Apple’s public catalog"))
                    continue
                }
                guard let installed = app.version, Version(installed).isComparable, Version(entry.version).isComparable else {
                    record(app, .unknown(reason: "Its version can’t be compared"))
                    continue
                }
                let runsHere = entry.minimumSystem.map { Version($0) <= system } ?? true
                guard Version(entry.version) > Version(installed), runsHere else {
                    record(app, .upToDate)
                    continue
                }
                partial.updates.append(UpdateItem(
                    id: "mas:\(entry.appID)", name: app.name, source: .appStore,
                    installedVersion: installed, availableVersion: entry.version,
                    method: .appStorePage(appID: entry.appID), appPath: app.path, bundleID: app.bundleID,
                    note: "Found in Apple’s public catalog. The App Store installs it: TrueMacUpdater opens it there."))
                record(app, .updateAvailable(version: entry.version))
            }
            progress(.appStore, .finished(updates: partial.updates.count))
        } catch {
            partial.issues.append(SourceIssue(
                source: .appStore, message: "Apple’s app catalog couldn’t be reached, so App Store apps weren’t checked.",
                suggestion: error.localizedDescription))
            for app in apps { record(app, .unknown(reason: "The App Store check failed")) }
            progress(.appStore, .failed(error.localizedDescription))
        }
        return partial
    }

    /// Homebrew formulae and casks, plus every app that did not come from the App Store. These are
    /// handled together because Homebrew's catalog is also how hand-installed apps are identified.
    private func checkHomebrewAndApps(
        _ apps: [InstalledApp], allApps: [InstalledApp], _ progress: @escaping @Sendable (Source, CheckPhase) -> Void
    ) async -> Partial {
        var partial = Partial()
        progress(.application, .started)

        let brew = disabled.contains(.homebrew) ? nil : Homebrew.locate()
        var outdated = Homebrew.Outdated(formulae: [], casks: [])
        var installedCasks: [String] = []
        var installedCaskApps: [String: [String]] = [:]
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
            // What Homebrew installed is asked first and separately: it must be known even when
            // the outdated check fails, or Homebrew's apps would be mistaken for hand-installed ones.
            installedCasks = await brew.installedCasks()
            installedCaskApps = await brew.installedCaskApps()
            do {
                outdated = try await brew.outdated()
                partial.counts[Source.homebrew.rawValue] = await brew.installedFormulae().count
            } catch {
                brewFailed = true
                partial.issues.append(SourceIssue(source: .homebrew, message: error.localizedDescription))
                progress(.homebrew, .failed(error.localizedDescription))
            }
        }

        var catalog: CaskCatalog?
        switch await catalogLoad {
        case .success(let loaded):
            catalog = loaded
            if let since = loaded.staleSince {
                partial.issues.append(SourceIssue(
                    source: .application,
                    message: "Homebrew’s app catalog couldn’t be refreshed, so apps were compared with a copy from \(since.formatted(date: .abbreviated, time: .shortened)).",
                    suggestion: "Newer versions published since then won’t show. Check your connection, then check again."))
            }
        case .failure(let error):
            partial.issues.append(SourceIssue(
                source: .application, message: error.localizedDescription,
                suggestion: "Apps that are only known through the catalog show as Not Tracked until it loads."))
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
            // Homebrew's own answer first; the public catalog only as a fallback.
            let names = installedCaskApps[token] ?? catalog?.cask(token)?.appNames ?? []
            for appName in names { caskForApp[appName.lowercased()] = token }
        }
        // TrueMacUpdater's own cask is left out: it updates itself through SelfUpdate, and having
        // Homebrew replace the app while it is running the update would be a second, worse path.
        let outdatedCasks = Dictionary(
            outdated.casks.filter { !Self.isOwnCask($0.name) }.map { ($0.name, $0) },
            uniquingKeysWith: { a, _ in a })

        // Every app is resolved on its own, all at once: most need a network answer.
        let labels = InstallomatorLoader()
        let resolver = AppResolver(
            hasHomebrew: brew != nil, catalog: catalog, caskForApp: caskForApp,
            outdatedCasks: outdatedCasks, labels: labels, disabled: disabled,
            sharedBundleIDs: Set(Dictionary(grouping: apps.compactMap(\.bundleID), by: { $0 }).filter { $0.value.count > 1 }.keys),
            installedApps: allApps)
        let appAtPath = Dictionary(apps.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        var casksWithApp = Set<String>()
        await withTaskGroup(of: AppResolver.Resolution.self) { group in
            for app in apps { group.addTask { await resolver.resolve(app) } }
            for await resolution in group {
                var record = resolution.record
                if let item = resolution.item {
                    if let app = appAtPath[record.path], isAlreadyInstalled(item, app) {
                        record.status = .upToDate
                        record.link = nil
                    } else {
                        partial.updates.append(item)
                    }
                }
                partial.apps.append(record)
                if let token = resolution.homebrewToken { casksWithApp.insert(token) }
            }
        }
        if let problem = await labels.failure {
            partial.issues.append(SourceIssue(
                source: .application, message: problem,
                suggestion: "Apps that are only known through it show as Not Tracked until it loads."))
        }

        // Homebrew casks that aren't a single app in /Applications (fonts, drivers, third-party taps).
        for (token, entry) in outdatedCasks where !casksWithApp.contains(token) && !entry.pinned {
            partial.updates.append(UpdateItem(
                id: "cask:\(token)", name: catalog?.cask(token)?.displayName ?? token, source: .application,
                installedVersion: Self.visibleVersion(entry.installed),
                availableVersion: Self.visibleVersion(entry.current),
                method: .brewCask(token: token), homepage: catalog?.cask(token)?.homepage))
        }

        partial.counts[Source.application.rawValue] = partial.apps.filter { $0.management.isTracked }.count
        progress(.application, .finished(updates: partial.updates.filter { $0.source == .application && !$0.method.isManual }.count))
        return partial
    }

    private static func loadCatalog() async -> Result<CaskCatalog, Error> {
        do { return .success(try await CaskCatalog.load()) } catch { return .failure(error) }
    }

    /// `5.4.0,30093` -> `5.4.0`
    static func visibleVersion(_ version: String) -> String {
        String(version.split(separator: ",", maxSplits: 1).first ?? Substring(version))
    }

    private func checkNpm(_ progress: @Sendable (Source, CheckPhase) -> Void) async -> Partial {
        var partial = Partial()
        guard !disabled.contains(.npm), let npm = Npm.locate() else { return partial }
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

    private func checkPnpm(_ progress: @Sendable (Source, CheckPhase) -> Void) async -> Partial {
        var partial = Partial()
        guard !disabled.contains(.pnpm), let pnpm = Pnpm.locate() else { return partial }
        progress(.pnpm, .started)
        do {
            let installed = try await pnpm.installed()
            partial.counts[Source.pnpm.rawValue] = installed.count
            for update in try await pnpm.outdated(installed) {
                partial.updates.append(UpdateItem(
                    id: "pnpm:\(update.package)", name: update.package, source: .pnpm,
                    installedVersion: update.installed, availableVersion: update.latest,
                    method: .pnpm(package: update.package)))
            }
            progress(.pnpm, .finished(updates: partial.updates.count))
        } catch {
            partial.issues.append(SourceIssue(source: .pnpm, message: error.localizedDescription))
            progress(.pnpm, .failed(error.localizedDescription))
        }
        return partial
    }

    // MARK: - Remembering what was installed

    /// Some sources number a version differently from the app itself: the source says `4.2.1`, the
    /// app it delivers says `4.2`. Compared by number alone, that update would be on offer for
    /// ever, however often it is installed. So each finished install is remembered with the
    /// version the source gave it and what the app then said of itself. While both still hold,
    /// the installed copy *is* the version on offer.
    func rememberInstall(_ item: UpdateItem, _ now: InstalledApp) {
        guard let offered = item.availableVersion else { return }
        installs.set(Self.installKey(item, now), "\(offered)|\(now.version ?? "")|\(now.build ?? "")")
    }

    func isAlreadyInstalled(_ item: UpdateItem, _ app: InstalledApp) -> Bool {
        switch item.method {
        case .sparkle, .download: break
        default: return false      // a package manager keeps its own record
        }
        guard let offered = item.availableVersion else { return false }
        return installs.value(Self.installKey(item, app), maxAge: .infinity)
            == "\(offered)|\(app.version ?? "")|\(app.build ?? "")"
    }

    private static func installKey(_ item: UpdateItem, _ app: InstalledApp) -> String { "\(item.id)|\(app.path)" }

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
            case .npm, .pnpm: return 1
            case .brewCask, .brewAdopt, .sparkle, .download: return 2
            case .appStore: return 3
            case .softwareUpdate: return 4
            case .systemSettings, .appStorePage, .manual: return 5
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
            case .systemSettings, .appStorePage, .manual: handoffs.append(item)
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

        await handOff(handoffs, events: events)
    }

    /// Updates that something else has to finish: restart-required macOS updates (System
    /// Settings), App Store updates found without `mas` (the App Store), and check-only notices
    /// (the page the new version is on). Nothing is quit and nothing is installed here.
    private func handOff(_ items: [UpdateItem], events: @escaping @Sendable (UpdateEvent) -> Void) async {
        guard !items.isEmpty else { return }
        func open(_ url: URL) async {
            // Only the App Store and System Settings may be opened by their own schemes; every
            // other address must be an ordinary https one.
            guard url.isSecureWeb || url == SystemUpdates.settingsURL || url.scheme == "macappstore" else { return }
            await MainActor.run { _ = NSWorkspace.shared.open(url) }
        }
        func finish(_ item: UpdateItem, _ message: String) {
            events(.started(id: item.id))
            events(.finished(id: item.id, outcome: .handedOff(message)))
        }

        let system = items.filter { $0.method == .systemSettings }
        if !system.isEmpty {
            await open(SystemUpdates.settingsURL)
            system.forEach { finish($0, "Opened Software Update. Install and restart from there.") }
        }

        let store: [(UpdateItem, String)] = items.compactMap { item in
            if case .appStorePage(let appID) = item.method { return (item, appID) }
            return nil
        }
        if store.count == 1 {
            await open(AppStoreLookup.storePage(appID: store[0].1))
            finish(store[0].0, "Opened in the App Store. Click Update there.")
        } else if !store.isEmpty {
            // One window for all of them, not one per app.
            await open(AppStore.updatesPageURL)
            store.forEach { finish($0.0, "Opened the App Store’s Updates page. Click Update All there.") }
        }

        for item in items {
            guard case .manual(let page) = item.method else { continue }
            guard page.isSecureWeb else {
                events(.started(id: item.id))
                events(.finished(id: item.id, outcome: .failed("The address of the new version isn’t a secure web address, so it was not opened.")))
                continue
            }
            await open(page)
            finish(item, "Opened \(page.host ?? "the page") where version \(item.availableVersion ?? "the new version") is. TrueMacUpdater can’t install this one itself.")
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

        // The list may be older than the app. Don't quit anything for an update that is there.
        if let now = Self.reachedWithoutUs(item) {
            log("\(item.name) is already version \(now), so there is nothing to install.")
            events(.finished(id: item.id, outcome: .updated(newVersion: now)))
            return
        }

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

    /// The version on disk, when the app has reached the version on offer although this update
    /// didn't install it. Quitting an app is often what makes its own updater install the update
    /// it had waiting, so this can become true at any moment of an update.
    static func reachedWithoutUs(_ item: UpdateItem) -> String? {
        guard let now = item.appPath.flatMap(InstalledApp.read(at:))?.version,
              let before = item.installedVersion, let offered = item.availableVersion,
              Version(now).isComparable, Version(before).isComparable, Version(offered).isComparable,
              Version(now) > Version(before), Version(now) >= Version(offered) else { return nil }
        return now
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
        /// Records a finished install of TrueMacUpdater's own and reports the version now on disk.
        func installed() -> UpdateOutcome {
            if let now = item.appPath.flatMap(InstalledApp.read(at:)) { rememberInstall(item, now) }
            return .updated(newVersion: diskVersion())
        }
        /// What to report when TrueMacUpdater's own install stopped. If the app got to the offered
        /// version by itself meanwhile, there is nothing left to do and nothing has failed.
        func stopped(_ error: Error) -> UpdateOutcome {
            guard let now = Self.reachedWithoutUs(item) else { return .failed(error.localizedDescription) }
            log("\(item.name) updated itself to version \(now) in the meantime, so its own copy was kept.")
            return .updated(newVersion: now)
        }
        let before = item.appPath.map(Installer.Fingerprint.init)
        /// Homebrew marks everything it installs as freshly downloaded, which makes macOS ask
        /// "are you sure you want to open it?" again after every update.
        func caskOutcome(of result: ShellResult) async -> UpdateOutcome {
            // Homebrew also exits 0 when it decides there is nothing to do, so the app on disk
            // is the judge, as it is for the App Store.
            if result.ok, let before, let path = item.appPath, Installer.Fingerprint(path) == before {
                if let now = Self.reachedWithoutUs(item) {
                    log("\(item.name) is already version \(now), so there was nothing to install.")
                    return .updated(newVersion: now)
                }
                return .failed("Homebrew finished without an error, but \(item.name) on disk is still version \(before.version ?? "?").")
            }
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
                return installed()
            } catch {
                // The app's own download couldn't be used (for example it is an installer package).
                // Homebrew's catalog lists a plain download of this same app, so use that.
                guard let fallback = item.fallback, Self.reachedWithoutUs(item) == nil else { return stopped(error) }
                log(error.localizedDescription)
                log("Installing the copy listed in Homebrew’s catalog instead…")
                do {
                    try await Installer.install(Installer.Request(fallback), over: app, log: log)
                    return .updated(newVersion: diskVersion())   // not the version that was offered
                } catch {
                    return stopped(error)
                }
            }

        case .download(let download):
            guard let path = item.appPath, let app = InstalledApp.read(at: path) else {
                return .failed("\(item.name) is no longer installed.")
            }
            do {
                try await Installer.install(Installer.Request(download), over: app, log: log)
                return installed()
            } catch {
                return stopped(error)
            }

        case .npm(let package):
            guard let npm = Npm.locate() else { return .failed("npm is no longer installed.") }
            return outcome(of: await npm.update(package, onLine: log), version: item.availableVersion)

        case .pnpm(let package):
            guard let pnpm = Pnpm.locate() else { return .failed("pnpm is no longer installed.") }
            let result = await pnpm.update(package, onLine: log)
            // pnpm can hold a very new release back and still exit 0, so ask it what is there now.
            guard result.ok, let now = (try? await pnpm.installed())?[package] else {
                return outcome(of: result, version: item.availableVersion)
            }
            return now == item.installedVersion
                ? .failed("pnpm finished without an error, but \(package) is still version \(now).")
                : .updated(newVersion: now)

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

        case .softwareUpdate, .systemSettings, .appStorePage, .manual:
            return .failed("Internal error: this update is handled outside the installer.")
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
    ///
    /// Check-only notices are never offered: TrueMacUpdater can't install them, so they must not
    /// be part of "Update All". They are listed separately by `notices(_:)`.
    func offered(_ settings: Settings) -> [UpdateItem] {
        updates.filter { item in
            !item.method.isManual && !settings.ignored.contains(item.id) && !Self.isForReview(item, settings)
        }
    }

    /// Updates that need a decision before they are installed: a match by name alone (unless the
    /// person opted in), or a major upgrade. Neither is ever part of "Update All".
    func needsReview(_ settings: Settings) -> [UpdateItem] {
        updates.filter { !$0.method.isManual && !settings.ignored.contains($0.id) && Self.isForReview($0, settings) }
    }

    private static func isForReview(_ item: UpdateItem, _ settings: Settings) -> Bool {
        item.isMajorUpgrade || (item.confidence == .nameOnly && !settings.includeNameOnlyMatches)
    }

    /// Updates that exist but are held back by a preference.
    func heldBack(_ settings: Settings) -> [UpdateItem] {
        let offeredIDs = Set(offered(settings).map(\.id))
        return updates.filter { !$0.method.isManual && !offeredIDs.contains($0.id) }
    }

    /// Newer versions TrueMacUpdater found but can't install, each with the page it is on.
    func notices(_ settings: Settings) -> [UpdateItem] {
        updates.filter { $0.method.isManual && !settings.ignored.contains($0.id) }
    }
}
