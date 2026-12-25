import AppKit
import Observation
import TMUCore

/// Everything the window shows. Views hold no state of their own.
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    enum Tab: Hashable { case updates, apps }

    enum RowState: Equatable {
        case idle
        case queued
        case running
        case finished(UpdateOutcome)
    }

    enum SourceProgress: Equatable {
        case checking
        case done(Int)
        case failed
    }

    // Persistent
    var settings = Settings.load() { didSet { if settings != oldValue { settings.save() } } }

    // Check
    private(set) var result: CheckResult?
    private(set) var isChecking = false
    private(set) var sourceProgress: [Source: SourceProgress] = [:]

    /// A newer TrueMacUpdater than this one, if GitHub has one.
    private(set) var newerRelease: SelfUpdate.Release?

    /// Updating TrueMacUpdater itself.
    enum SelfUpdateState: Equatable {
        case idle
        case installing(String)
        case failed(String)
    }
    private(set) var selfUpdateState: SelfUpdateState = .idle
    /// The release the person has been asked to confirm installing.
    var selfUpdatePrompt: SelfUpdate.Release?

    // Update run
    private(set) var isUpdating = false
    private(set) var stopRequested = false
    private(set) var rowStates: [String: RowState] = [:]
    private(set) var runTotal = 0
    private(set) var runFinished = 0
    private(set) var currentName: String?

    // Activity
    private(set) var activity: [ActivityLine] = []
    private(set) var itemLogs: [String: [String]] = [:]

    // View state
    var tab: Tab = .updates
    var showActivity = false
    var expanded: Set<String> = []
    var runningPrompt: RunningPrompt?
    var passwordPrompt: PasswordPrompt?
    /// What is typed into the password sheet. Cleared the moment it has been used.
    var passwordEntry = ""
    private(set) var passwordError: String?
    private(set) var isVerifyingPassword = false

    struct ActivityLine: Identifiable, Equatable {
        let id: Int
        let text: String
        let isHeading: Bool
    }

    struct RunningPrompt: Identifiable {
        let id = UUID()
        let items: [UpdateItem]
        let runningNames: [String]
    }

    /// A pending request for the administrator password, shown as a sheet.
    struct PasswordPrompt: Identifiable {
        let id = UUID()
        let items: [UpdateItem]
        let policy: RunningAppPolicy

        /// The updates that are the reason the password is needed.
        var privilegedNames: [String] { items.filter(\.method.needsAdministrator).map(\.name) }
    }

    private let engine = Engine()
    private let stopFlag = StopFlag()
    private var nextLineID = 0

    private init() {}

    // MARK: - Derived state

    var isBusy: Bool { isChecking || isUpdating }

    /// Sources that haven't answered yet during a check.
    var sourcesStillChecking: [Source] {
        Source.allCases.filter { sourceProgress[$0] == .checking }
    }

    func state(_ item: UpdateItem) -> RowState { rowStates[item.id] ?? .idle }

    /// Updates on offer, including ones already handled this session (so their result stays visible).
    var offered: [UpdateItem] { result?.offered(settings) ?? [] }

    /// Offered updates that still need installing.
    var pending: [UpdateItem] {
        offered.filter { item in
            if case .finished(let outcome) = state(item), outcome.isSuccess { return false }
            return true
        }
    }

    var needsReview: [UpdateItem] { result?.needsReview(settings) ?? [] }

    /// Newer versions TrueMacUpdater found but can't install. Never part of Update All.
    var notices: [UpdateItem] { result?.notices(settings) ?? [] }

    /// Opens the page a check-only update is on.
    func openNotice(_ item: UpdateItem) {
        if case .manual(let page) = item.method, page.isSecureWeb { NSWorkspace.shared.open(page) }
    }

    var ignoredUpdates: [UpdateItem] {
        (result?.updates ?? []).filter { settings.ignored.contains($0.id) }
    }

    var updatedCount: Int {
        rowStates.values.filter { if case .finished(.updated) = $0 { return true } else { return false } }.count
    }

    var problemCount: Int {
        offered.filter { item in
            if case .finished(let outcome) = state(item), !outcome.isSuccess { return true }
            return false
        }.count
    }

    // MARK: - Checking

    func refresh() {
        guard !isBusy else { return }
        isChecking = true
        sourceProgress = [:]
        // On the first check, show each source's results as they arrive. On later checks keep the
        // existing list on screen until the new one is complete, so rows don't jump around.
        let showPartials = result == nil
        // Independently of the main check, see whether TrueMacUpdater itself has a newer release.
        Task { newerRelease = await SelfUpdate.newerRelease() }
        Task {
            let fresh = await engine.check(progress: { source, phase in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        switch phase {
                        case .started: AppModel.shared.sourceProgress[source] = .checking
                        case .finished(let count): AppModel.shared.sourceProgress[source] = .done(count)
                        case .failed: AppModel.shared.sourceProgress[source] = .failed
                        }
                    }
                }
            }, partial: { partial in
                guard showPartials else { return }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if AppModel.shared.isChecking { AppModel.shared.result = partial }
                    }
                }
            })
            // Partial results travel through the main queue; let them land before the final one.
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            result = fresh
            rowStates = [:]
            itemLogs = [:]
            expanded = []
            isChecking = false
        }
    }

    // MARK: - Updating

    func requestUpdateAll() { requestUpdate(pending) }

    /// Starts an update, first asking about open apps if any would need to quit.
    func requestUpdate(_ items: [UpdateItem]) {
        guard !isBusy, !items.isEmpty else { return }
        let running = items.filter {
            !$0.method.isHandOff && $0.appPath != nil
                && RunningApps.isRunning(bundleID: $0.bundleID) && !RunningApps.isHost(bundleID: $0.bundleID)
        }
        if settings.runningApps == .quitAndReopen, !running.isEmpty {
            runningPrompt = RunningPrompt(items: items, runningNames: running.map(\.name))
        } else {
            start(items, policy: settings.runningApps)
        }
    }

    /// Starts an update run, first asking for the administrator password if any item needs it.
    func start(_ items: [UpdateItem], policy: RunningAppPolicy) {
        guard !isBusy, !items.isEmpty else { return }
        if items.contains(where: \.method.needsAdministrator) {
            passwordEntry = ""
            passwordError = nil
            // Give a prompt that led here (the open-apps alert) time to close first.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                MainActor.assumeIsolated {
                    AppModel.shared.passwordPrompt = PasswordPrompt(items: items, policy: policy)
                }
            }
        } else {
            begin(items, policy: policy, credentials: nil)
        }
    }

    /// Verifies the typed password and, if it is right, starts the run with it.
    func submitPassword() {
        guard let prompt = passwordPrompt, !passwordEntry.isEmpty, !isVerifyingPassword else { return }
        let typed = passwordEntry
        passwordEntry = ""
        passwordError = nil
        isVerifyingPassword = true
        Task {
            let credentials = AdminPassword(typed)
            let accepted = await credentials?.verify() ?? false
            isVerifyingPassword = false
            if let credentials, accepted {
                passwordPrompt = nil
                begin(prompt.items, policy: prompt.policy, credentials: credentials)
            } else {
                credentials?.invalidate()
                passwordError = "That password didn’t work. Try again."
            }
        }
    }

    /// Runs only the updates that don't need the password.
    func continueWithoutPassword() {
        guard let prompt = passwordPrompt else { return }
        passwordPrompt = nil
        passwordEntry = ""
        begin(prompt.items.filter { !$0.method.needsAdministrator }, policy: prompt.policy, credentials: nil)
    }

    func cancelPasswordPrompt() {
        passwordPrompt = nil
        passwordEntry = ""
        passwordError = nil
    }

    private func begin(_ items: [UpdateItem], policy: RunningAppPolicy, credentials: AdminPassword?) {
        guard !isBusy, !items.isEmpty else {
            credentials?.invalidate()
            return
        }
        isUpdating = true
        stopRequested = false
        stopFlag.set(false)
        runTotal = items.count
        runFinished = 0
        currentName = nil
        for item in items { rowStates[item.id] = .queued; itemLogs[item.id] = [] }
        let names = Dictionary(items.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        let flag = stopFlag

        Task {
            await engine.update(
                items, runningApps: policy, credentials: credentials, shouldStop: { flag.value }
            ) { event in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { AppModel.shared.handle(event, names: names) }
                }
            }
            // Events are delivered through the main queue; let the last ones land before finishing.
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            // The password is needed for exactly one run. Forget it now.
            credentials?.invalidate()
            isUpdating = false
            currentName = nil
        }
    }

    func stopAfterCurrent() {
        stopRequested = true
        stopFlag.set(true)
    }

    private func handle(_ event: UpdateEvent, names: [String: String]) {
        switch event {
        case .started(let id):
            rowStates[id] = .running
            currentName = names[id]
            appendActivity("Updating \(names[id] ?? id)", heading: true)
        case .log(let id, let line):
            if let id {
                var lines = itemLogs[id] ?? []
                lines.append(line)
                if lines.count > 400 { lines.removeFirst(lines.count - 400) }
                itemLogs[id] = lines
            }
            appendActivity(line, heading: false)
        case .finished(let id, let outcome):
            rowStates[id] = .finished(outcome)
            if case .updated(let version) = outcome, let item = result?.updates.first(where: { $0.id == id }) {
                result?.markUpdated(item, version: version)
            }
            runFinished += 1
            let name = names[id] ?? id
            switch outcome {
            case .updated(let version): appendActivity("✓ \(name)\(version.map { " \($0)" } ?? "") installed", heading: false)
            case .handedOff(let message): appendActivity("↗ \(name): \(message)", heading: false)
            case .skipped(let reason):
                appendActivity("– \(name) skipped: \(reason)", heading: false)
                expanded.insert(id)
            case .failed(let reason):
                appendActivity("✗ \(name) failed: \(reason)", heading: false)
                expanded.insert(id)
            }
        }
    }

    private func appendActivity(_ text: String, heading: Bool) {
        nextLineID += 1
        activity.append(ActivityLine(id: nextLineID, text: text, isHeading: heading))
        if activity.count > 3000 { activity.removeFirst(activity.count - 3000) }
    }

    // MARK: - Updating TrueMacUpdater itself

    var isInstallingSelfUpdate: Bool {
        if case .installing = selfUpdateState { return true }
        return false
    }

    /// The version badge was clicked while a newer release exists.
    func requestSelfUpdate() {
        guard let release = newerRelease, !isBusy, !isInstallingSelfUpdate else { return }
        // A release without a signed archive, or a copy not installed as an app, can only be
        // updated by hand: go to the release page.
        guard release.canInstall, SelfUpdate.installedAppURL != nil else {
            NSWorkspace.shared.open(release.page)
            return
        }
        selfUpdatePrompt = release
    }

    /// Downloads, verifies and installs `release`, then quits and reopens as the new version.
    func installSelfUpdate(_ release: SelfUpdate.Release) {
        guard !isBusy, !isInstallingSelfUpdate, let appURL = SelfUpdate.installedAppURL else { return }
        selfUpdateState = .installing("Downloading…")
        appendActivity("Updating TrueMacUpdater to \(release.version)", heading: true)
        Task {
            do {
                try await SelfUpdate.install(release, replacing: appURL) { line in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            AppModel.shared.appendActivity(line, heading: false)
                            AppModel.shared.selfUpdateState = .installing(line)
                        }
                    }
                }
                selfUpdateState = .installing("Restarting…")
                SelfUpdate.relaunchAfterExit(appURL)
                NSApp.terminate(nil)
            } catch {
                appendActivity("✗ \(error.localizedDescription)", heading: false)
                selfUpdateState = .failed(error.localizedDescription)
            }
        }
    }

    func dismissSelfUpdateFailure() { selfUpdateState = .idle }

    // MARK: - Preferences

    func ignore(_ item: UpdateItem) { settings.ignored.insert(item.id) }
    func stopIgnoring(_ id: String) { settings.ignored.remove(id) }

    func name(forIgnored id: String) -> String {
        result?.updates.first { $0.id == id }?.name ?? id
    }
}

/// A flag the update engine can poll from any thread.
final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false

    var value: Bool {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    func set(_ newValue: Bool) {
        lock.lock(); stored = newValue; lock.unlock()
    }
}
