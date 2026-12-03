import Foundation

/// Where an update comes from. Also the grouping shown in the UI, in this order.
public enum Source: String, Codable, CaseIterable, Sendable {
    case system
    case appStore
    case application
    case homebrew
    case npm

    public var title: String {
        switch self {
        case .system: return "macOS"
        case .appStore: return "App Store"
        case .application: return "Applications"
        case .homebrew: return "Homebrew Packages"
        case .npm: return "npm Packages"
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
    case npm(package: String)

    /// Short label for the mechanism, shown as a badge.
    public var badge: String {
        switch self {
        case .softwareUpdate, .systemSettings: return "Software Update"
        case .appStore: return "App Store"
        case .brewFormula, .brewCask: return "Homebrew"
        case .brewAdopt: return "Homebrew Cask"
        case .sparkle: return "Developer"
        case .npm: return "npm"
        }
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
    /// For Sparkle updates: the Homebrew cask to install instead if the app's own download can't be used.
    public var fallbackCask: String?

    public init(
        id: String, name: String, source: Source,
        installedVersion: String?, availableVersion: String?,
        method: UpdateMethod, appPath: String? = nil, bundleID: String? = nil,
        confidence: MatchConfidence = .verified, homepage: URL? = nil,
        needsRestart: Bool = false, note: String? = nil, fallbackCask: String? = nil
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
        self.fallbackCask = fallbackCask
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
    /// Part of macOS; updated with the system.
    case system
    /// Nothing TrueMacUpdater can check. The string says why, in plain words.
    case untracked(reason: String)

    public var label: String {
        switch self {
        case .appStore: return "App Store"
        case .homebrew: return "Homebrew"
        case .catalog(_, .verified): return "Homebrew catalog"
        case .catalog(_, .nameOnly): return "Homebrew catalog (name match)"
        case .sparkle: return "Developer’s update feed"
        case .system: return "Part of macOS"
        case .untracked: return "Not tracked"
        }
    }

    public var isTracked: Bool {
        if case .untracked = self { return false }
        return true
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
