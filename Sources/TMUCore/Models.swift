import Foundation

/// Where an update comes from. Also the grouping shown in the UI, in this order.
public enum Source: String, Codable, CaseIterable, Sendable {
    case system
    case appStore
    case application
    case homebrew
    case npm
    case pnpm

    public var title: String {
        switch self {
        case .system: return "macOS"
        case .appStore: return "App Store"
        case .application: return "Applications"
        case .homebrew: return "Homebrew Packages"
        case .npm: return "npm Packages"
        case .pnpm: return "pnpm Packages"
        }
    }
}

/// How sure TrueMacUpdater is that an app on disk is the same product as an entry in the Homebrew catalog.
public enum MatchConfidence: String, Codable, Sendable {
    /// The catalog entry names this app's bundle identifier or the app's vendor domain.
    case verified
    /// Only the file name matched. Shown, but never installed without the person opting in.
    case nameOnly
}

/// A downloadable update described by an app's own Sparkle feed.
public struct SparkleUpdate: Codable, Hashable, Sendable {
    public var downloadURL: URL
    public var build: String
    public var shortVersion: String
    public var edSignature: String?
    public var expectedLength: Int64?
    /// The developer marked this as a major upgrade for the installed version: Sparkle never
    /// installs one without asking, because it can cost money or drop features.
    public var isMajorUpgrade = false
    /// The feed also lists a major upgrade, held back in favour of this update. Whatever another
    /// source calls the newest version may be that upgrade.
    public var isMajorUpgradeWaiting = false
}

/// A download TrueMacUpdater installs itself, from a source other than a Sparkle feed.
///
/// Every such download goes through `Installer`, which checks it against whatever this carries
/// (a checksum, the expected developer team) and always against the copy already installed.
public struct Download: Codable, Hashable, Sendable {
    /// Where the download was learned from.
    public enum Origin: Codable, Hashable, Sendable {
        /// Homebrew's cask catalog (the download address and checksum Homebrew itself would use).
        case cask(token: String)
        /// The app's own electron-updater feed, named in its `app-update.yml`.
        case electron
        /// An Installomator label.
        case installomator(label: String)
        /// A release of the app's GitHub repository.
        case github(repository: String)
    }

    public var url: URL
    /// The version this download installs, as people see it.
    public var version: String
    /// Hex SHA-256 the file must have, when the source publishes one.
    public var sha256: String?
    /// Base64 SHA-512 the file must have (electron-updater feeds).
    public var sha512: String?
    /// The Apple Developer team the source says signs this app (Installomator).
    public var expectedTeamID: String?
    public var origin: Origin

    public init(
        url: URL, version: String, sha256: String? = nil, sha512: String? = nil,
        expectedTeamID: String? = nil, origin: Origin
    ) {
        self.url = url
        self.version = version
        self.sha256 = sha256
        self.sha512 = sha512
        self.expectedTeamID = expectedTeamID
        self.origin = origin
    }
}

/// What one source found for one app.
public enum Finding: Hashable, Sendable {
    /// The installed copy is the newest the source knows.
    case current
    /// A newer version that TrueMacUpdater can download, verify and install.
    case update(Download)
    /// A newer version exists, but not in a form TrueMacUpdater can install. `page` is where it is.
    case notice(version: String, page: URL)
}

/// The concrete mechanism that installs one update.
public enum UpdateMethod: Codable, Hashable, Sendable {
    /// `softwareupdate --install <label>` (needs an administrator password).
    case softwareUpdate(label: String)
    /// A macOS update that needs a restart: handed to System Settings rather than installed silently.
    case systemSettings
    /// `mas update <id>` (needs an administrator password).
    case appStore(appID: String)
    case brewFormula(name: String)
    /// A cask Homebrew already manages.
    case brewCask(token: String)
    /// An app installed by hand that Homebrew has a cask for. Installing it hands the app to Homebrew.
    case brewAdopt(token: String)
    /// Downloaded and verified from the app's own Sparkle feed.
    case sparkle(SparkleUpdate)
    /// Downloaded, verified and installed by TrueMacUpdater from another source.
    case download(Download)
    /// A Mac App Store update found without the `mas` tool: the App Store installs it.
    case appStorePage(appID: String)
    /// A newer version exists but TrueMacUpdater can't install it. `page` is where to get it.
    case manual(page: URL)
    case npm(package: String)
    case pnpm(package: String)

    /// Short label for the mechanism, shown as a badge.
    public var badge: String {
        switch self {
        case .softwareUpdate, .systemSettings: return "Software Update"
        case .appStore: return "App Store"
        case .brewFormula, .brewCask: return "Homebrew"
        case .brewAdopt: return "Homebrew Cask"
        case .sparkle: return "Developer"
        case .download(let download):
            switch download.origin {
            case .cask: return "Homebrew Catalog"
            case .electron: return "Developer"
            case .installomator: return "Installomator"
            case .github: return "GitHub"
            }
        case .appStorePage: return "App Store"
        case .manual: return "Check Only"
        case .npm: return "npm"
        case .pnpm: return "pnpm"
        }
    }

    /// True when something other than TrueMacUpdater finishes the update (System Settings, the
    /// App Store, or the person, from a web page). Nothing is quit or replaced for these.
    public var isHandOff: Bool {
        switch self {
        case .systemSettings, .appStorePage, .manual: return true
        default: return false
        }
    }

    /// True when TrueMacUpdater can't finish this update itself and only points to it.
    public var isManual: Bool {
        if case .manual = self { return true }
        return false
    }

    public var needsAdministrator: Bool {
        switch self {
        case .softwareUpdate, .appStore: return true
        default: return false
        }
    }
}

/// One thing that can be updated right now.
public struct UpdateItem: Identifiable, Hashable, Codable, Sendable {
    /// Stable across checks, so it can be used for the ignore list. e.g. `app:dev.zed.Zed`, `formula:git`.
    public var id: String
    public var name: String
    public var source: Source
    public var installedVersion: String?
    public var availableVersion: String?
    public var method: UpdateMethod
    /// The `.app` bundle on disk, when the update is for an application.
    public var appPath: String?
    public var bundleID: String?
    public var confidence: MatchConfidence
    public var homepage: URL?
    /// The Mac must restart to finish this update.
    public var needsRestart: Bool
    /// One short sentence of extra context, when there is something worth knowing.
    public var note: String?
    /// For Sparkle updates: a verified catalog download to install instead if the app's own
    /// download can't be used (for example because it is an installer package).
    public var fallback: Download?
    /// A major upgrade the developer wants people asked about. Shown for review, never installed
    /// by Update All.
    public var isMajorUpgrade: Bool

    public init(
        id: String, name: String, source: Source,
        installedVersion: String?, availableVersion: String?,
        method: UpdateMethod, appPath: String? = nil, bundleID: String? = nil,
        confidence: MatchConfidence = .verified, homepage: URL? = nil,
        needsRestart: Bool = false, note: String? = nil, fallback: Download? = nil,
        isMajorUpgrade: Bool = false
    ) {
        self.id = id
        self.name = name
        self.source = source
        self.installedVersion = installedVersion
        self.availableVersion = availableVersion
        self.method = method
        self.appPath = appPath
        self.bundleID = bundleID
        self.confidence = confidence
        self.homepage = homepage
        self.needsRestart = needsRestart
        self.note = note
        self.fallback = fallback
        self.isMajorUpgrade = isMajorUpgrade
    }
}

/// How an installed application gets its updates.
public enum AppManagement: Hashable, Codable, Sendable {
    case appStore
    /// Installed and tracked by Homebrew.
    case homebrew(token: String)
    /// Installed by hand, matched to a Homebrew cask.
    case catalog(token: String, confidence: MatchConfidence)
    /// Checked through the app's own Sparkle feed.
    case sparkle
    /// Checked through the app's own electron-updater feed.
    case electron
    /// Matched to an Installomator label by name and developer team.
    case installomator(label: String)
    /// Releases of the app's own GitHub repository.
    case github(repository: String)
    /// Part of macOS; updated with the system.
    case system
    /// A launcher or web app that belongs to another program and updates with it. The string names it.
    case helper(of: String)
    /// Installed together with another app, whose updates bring its own. The string names that app.
    case companion(of: String)
    /// Installed and kept current by another updater, such as Setapp. The string names it.
    case managed(by: String)
    /// TrueMacUpdater can see the latest version but can't install it. The string names the source.
    case checkOnly(source: String)
    /// Nothing TrueMacUpdater can check. The string says why, in plain words.
    case untracked(reason: String)

    public var label: String {
        switch self {
        case .appStore: return "App Store"
        case .homebrew: return "Homebrew"
        case .catalog(_, .verified): return "Homebrew catalog"
        case .catalog(_, .nameOnly): return "Homebrew catalog (name match)"
        case .sparkle, .electron: return "Developer’s update feed"
        case .installomator: return "Installomator"
        case .github: return "GitHub releases"
        case .system: return "Part of macOS"
        case .helper(let owner): return "Helper for \(owner)"
        case .companion(let owner): return "Comes with \(owner)"
        case .managed(let owner): return "Updated by \(owner)"
        case .checkOnly(let source): return "Check only (\(source))"
        case .untracked: return "Not tracked"
        }
    }

    /// Tracked means TrueMacUpdater has a verified source that can both report the latest version
    /// and install it. Check-only apps, apps another program updates, and untracked apps are not.
    public var isTracked: Bool {
        switch self {
        case .untracked, .helper, .companion, .managed, .checkOnly: return false
        default: return true
        }
    }

    public var isCheckOnly: Bool {
        if case .checkOnly = self { return true }
        return false
    }

    /// Another program on this Mac keeps it current, so there is nothing for TrueMacUpdater to do.
    public var isUpdatedElsewhere: Bool {
        switch self {
        case .helper, .companion, .managed: return true
        default: return false
        }
    }
}

public enum AppStatus: Hashable, Codable, Sendable {
    case upToDate
    case updateAvailable(version: String)
    /// Tracked, but the versions can't be compared (or the check failed). The string says why.
    case unknown(reason: String)
}

/// Every application found on disk, with what TrueMacUpdater knows about it. This is the "All Apps" view:
/// it exists so nothing is silently skipped.
public struct AppRecord: Identifiable, Hashable, Codable, Sendable {
    public var id: String { path }
    public var path: String
    public var name: String
    public var bundleID: String?
    public var version: String?
    public var management: AppManagement
    public var status: AppStatus
    /// Where the newer version can be found, for apps TrueMacUpdater can't update itself.
    public var link: URL?
    /// The app whose icon to show, for a launcher that has none of its own.
    public var iconPath: String?

    public init(
        path: String, name: String, bundleID: String?, version: String?,
        management: AppManagement, status: AppStatus, link: URL? = nil
    ) {
        self.path = path
        self.name = name
        self.bundleID = bundleID
        self.version = version
        self.management = management
        self.status = status
        self.link = link
    }
}

/// A problem with one source that did not stop the others from being checked.
public struct SourceIssue: Hashable, Codable, Sendable {
    public var source: Source
    public var message: String
    /// Something the person can do about it, when there is something.
    public var suggestion: String?

    public init(source: Source, message: String, suggestion: String? = nil) {
        self.source = source
        self.message = message
        self.suggestion = suggestion
    }
}

public struct CheckResult: Codable, Sendable {
    public var date: Date
    public var updates: [UpdateItem]
    public var apps: [AppRecord]
    public var issues: [SourceIssue]
    /// Number of Homebrew formulae, npm packages etc. checked, per source, for the summary line.
    public var checkedCounts: [String: Int]

    public var trackedCount: Int { checkedCounts.values.reduce(0, +) }

    /// True when every source answered. Only then does "no updates" mean "up to date".
    public var isComplete: Bool { issues.isEmpty }

    /// Records that `item` was just updated, so the list of apps agrees with what is on disk
    /// without a new check. The update itself stays in `updates`, for its result to be shown.
    public mutating func markUpdated(_ item: UpdateItem, version: String?) {
        guard let path = item.appPath, let index = apps.firstIndex(where: { $0.path == path }) else { return }
        apps[index].version = version ?? apps[index].version
        apps[index].status = .upToDate
        apps[index].link = nil
    }
}

public enum CheckPhase: Sendable {
    case started
    case finished(updates: Int)
    case failed(String)
}

/// What happened to one item during an update run.
public enum UpdateOutcome: Hashable, Sendable {
    case updated(newVersion: String?)
    /// Opened somewhere else to finish (System Settings for restart-required macOS updates).
    case handedOff(String)
    case skipped(String)
    case failed(String)

    public var isSuccess: Bool {
        switch self {
        case .updated, .handedOff: return true
        case .skipped, .failed: return false
        }
    }
}

public enum UpdateEvent: Sendable {
    case started(id: String)
    /// A line of live output. `id` is nil for output that belongs to a whole batch.
    case log(id: String?, line: String)
    case finished(id: String, outcome: UpdateOutcome)
}

/// What to do when an app that needs updating is open.
public enum RunningAppPolicy: String, Codable, CaseIterable, Sendable {
    /// Ask the app to quit (it can still prompt to save), update it, then reopen it.
    case quitAndReopen
    /// Leave open apps alone and report them as skipped.
    case skip
    /// Replace the app underneath the running copy; the new version loads next launch.
    case updateInPlace

    public var title: String {
        switch self {
        case .quitAndReopen: return "Quit, update, and reopen"
        case .skip: return "Skip apps that are open"
        case .updateInPlace: return "Update in the background"
        }
    }
}
