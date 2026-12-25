import AppKit
import Foundation

// MARK: - Settings

/// Preferences shared by the app and the command-line tool.
public struct Settings: Codable, Equatable, Sendable {
    /// IDs of items the person never wants offered (`UpdateItem.id`).
    public var ignored: Set<String> = []
    public var runningApps: RunningAppPolicy = .quitAndReopen
    /// Offer updates for apps matched to the Homebrew catalog by file name alone.
    public var includeNameOnlyMatches = false

    public init() {}

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ignored = try container.decodeIfPresent(Set<String>.self, forKey: .ignored) ?? []
        runningApps = try container.decodeIfPresent(RunningAppPolicy.self, forKey: .runningApps) ?? .quitAndReopen
        includeNameOnlyMatches = try container.decodeIfPresent(Bool.self, forKey: .includeNameOnlyMatches) ?? false
    }

    public static var supportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("TrueMacUpdater", isDirectory: true)
    }

    static var fileURL: URL { supportDirectory.appendingPathComponent("settings.json") }

    public static func load() -> Settings {
        guard let data = try? Data(contentsOf: fileURL),
              let settings = try? JSONDecoder().decode(Settings.self, from: data) else { return Settings() }
        return settings
    }

    public func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self) else { return }
        try? FileManager.default.createDirectory(at: Self.supportDirectory, withIntermediateDirectories: true)
        try? data.write(to: Self.fileURL, options: .atomic)
    }
}

// MARK: - Administrator password

/// The administrator password for one update run, typed by the person into the front end.
///
/// It is held in memory only, for the length of the run, and handed to `sudo` through a private
/// named pipe: `sudo` (and Homebrew, when it calls `sudo`) runs the askpass script, which reads
/// the pipe. It is never written to disk, passed as an argument, placed in the environment, or
/// logged. Call `invalidate()` as soon as the run ends.
public final class AdminPassword: @unchecked Sendable {
    /// The named pipe the askpass script reads.
    public let pipePath: String

    private let lock = NSLock()
    private var password: String
    private var stopped = false

    public init?(_ password: String) {
        // A reader that goes away mid-write must not take the whole app down with SIGPIPE.
        signal(SIGPIPE, SIG_IGN)

        let directory = Settings.supportDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        Self.removeAbandonedPipes(in: directory)
        pipePath = directory.appendingPathComponent("askpass-\(UUID().uuidString).pipe").path
        self.password = password
        guard mkfifo(pipePath, 0o600) == 0 else { return nil }

        let thread = Thread { [weak self] in self?.serve() }
        thread.name = "TrueMacUpdater password pipe"
        thread.start()
    }

    deinit { invalidate() }

    /// Removes pipes left by a run that was killed. They hold nothing (the password only ever
    /// passes through), but nothing else would tidy them up. Only day-old ones: a newer one may
    /// belong to a run in progress.
    static func removeAbandonedPipes(in directory: URL, olderThan age: TimeInterval = 24 * 3600) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: directory.path)) ?? []
        where name.hasPrefix("askpass-") && name.hasSuffix(".pipe") {
            let path = directory.appendingPathComponent(name).path
            guard let created = (try? fm.attributesOfItem(atPath: path))?[.creationDate] as? Date,
                  Date().timeIntervalSince(created) > age else { continue }
            unlink(path)
        }
    }

    /// Answers each reader of the pipe with the password, one line per open.
    private func serve() {
        while true {
            // Blocks until something opens the pipe for reading.
            let descriptor = open(pipePath, O_WRONLY)
            lock.lock()
            let (done, answer) = (stopped, password + "\n")
            lock.unlock()
            if descriptor < 0 { return }
            if done { close(descriptor); return }
            _ = answer.withCString { write(descriptor, $0, strlen($0)) }
            close(descriptor)
            // Let this reader finish and close before waiting for the next one.
            usleep(250_000)
        }
    }

    /// Forgets the password and removes the pipe. Safe to call more than once.
    public func invalidate() {
        lock.lock()
        let wasStopped = stopped
        stopped = true
        password = ""
        lock.unlock()
        guard !wasStopped else { return }
        // Wake the serving thread if it is waiting for a reader, then remove the pipe.
        let descriptor = open(pipePath, O_RDONLY | O_NONBLOCK)
        if descriptor >= 0 { close(descriptor) }
        unlink(pipePath)
    }

    /// Checks the password by asking `sudo` to validate it, without running anything.
    public func verify() async -> Bool {
        let result = await Shell.run(
            "/usr/bin/sudo", ["-A", "-k", "-v"],
            environment: Askpass.environment(reason: "check your password", credentials: self),
            timeout: 30)
        return result.ok
    }
}

/// Routes `sudo`'s password request (and Homebrew's, which calls `sudo -A` for the few apps that
/// need it) away from the terminal: to the password the person already typed into TrueMacUpdater when
/// there is one, otherwise to a standard macOS dialog.
public enum Askpass {
    static var scriptURL: URL { Settings.supportDirectory.appendingPathComponent("askpass.sh") }

    private static let script = """
    #!/bin/sh
    # Used by TrueMacUpdater as SUDO_ASKPASS. Prints the administrator password to stdout for sudo to read.
    # If TrueMacUpdater already has the password for this run, it is waiting in a private named pipe.
    if [ -n "$TMU_ASKPASS_PIPE" ] && [ -p "$TMU_ASKPASS_PIPE" ]; then
        exec /bin/cat "$TMU_ASKPASS_PIPE"
    fi
    # Otherwise ask with a standard dialog.
    reason="${TMU_ASKPASS_REASON:-install updates}"
    exec /usr/bin/osascript - "$reason" <<'APPLESCRIPT'
    on run argv
        set reason to item 1 of argv
        set answer to display dialog "TrueMacUpdater needs your Mac password to " & reason & "." with title "TrueMacUpdater" default answer "" with hidden answer buttons {"Cancel", "OK"} default button "OK" with icon caution
        return text returned of answer
    end run
    APPLESCRIPT

    """

    /// Environment for a command that may need the administrator password. `reason` completes the
    /// sentence "TrueMacUpdater needs your Mac password to …" in the fallback dialog.
    public static func environment(reason: String, credentials: AdminPassword? = nil) -> [String: String] {
        let url = scriptURL
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? String(contentsOf: url, encoding: .utf8)) != script {
            try? script.write(to: url, atomically: true, encoding: .utf8)
        }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)

        var environment = ["SUDO_ASKPASS": url.path, "TMU_ASKPASS_REASON": reason]
        if let credentials { environment["TMU_ASKPASS_PIPE"] = credentials.pipePath }
        return environment
    }

    /// True when a failed privileged command failed because the person dismissed the password dialog.
    public static func wasCancelled(_ result: ShellResult) -> Bool {
        let text = (result.stderr + result.stdout).lowercased()
        return text.contains("no password was provided") || text.contains("user canceled") || text.contains("(-128)")
    }
}

// MARK: - Gatekeeper

public enum Gatekeeper {
    /// True when macOS itself accepts the app: signed by an identified developer and notarized.
    public static func accepts(_ appPath: String) async -> Bool {
        await Shell.run("/usr/sbin/spctl", ["--assess", "--type", "execute", appPath], timeout: 60).ok
    }

    /// Removes the "downloaded from the internet" flag from an app, but only when Gatekeeper
    /// accepts it. The flag's only effect on such an app is the "are you sure you want to open it?"
    /// prompt; the signature and notarization checks are the ones that matter, and they are run
    /// here first. Returns true when the flag was present and has been cleared.
    @discardableResult
    public static func clearDownloadFlagIfTrusted(_ appPath: String) async -> Bool {
        let flag = "com.apple.quarantine"
        guard await Shell.run("/usr/bin/xattr", ["-p", flag, appPath]).ok else { return false }
        guard await accepts(appPath) else { return false }
        _ = await Shell.run("/usr/bin/xattr", ["-dr", flag, appPath], timeout: 120)
        return !(await Shell.run("/usr/bin/xattr", ["-p", flag, appPath]).ok)
    }
}

// MARK: - Running apps

public enum RunningApps {
    public static func instances(bundleID: String?) -> [NSRunningApplication] {
        guard let bundleID, !bundleID.isEmpty else { return [] }
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { !$0.isTerminated }
    }

    public static func isRunning(bundleID: String?) -> Bool {
        !instances(bundleID: bundleID).isEmpty
    }

    /// True when the app is TrueMacUpdater itself or a process TrueMacUpdater is running inside (for example the
    /// terminal the command-line tool was started from). Those must never be quit by TrueMacUpdater.
    public static func isHost(bundleID: String?) -> Bool {
        let hosts = Set(instances(bundleID: bundleID).map(\.processIdentifier))
        guard !hosts.isEmpty else { return false }
        var pid = getpid()
        for _ in 0..<32 {
            if hosts.contains(pid) { return true }
            let parent = parentPID(of: pid)
            if parent <= 1 || parent == pid { return false }
            pid = parent
        }
        return false
    }

    private static func parentPID(of pid: pid_t) -> pid_t {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return 0 }
        return info.kp_eproc.e_ppid
    }

    /// Asks an app to quit the polite way, so it can still prompt to save. Returns false if it is
    /// still open after `timeout` (typically because it is waiting on an unsaved document).
    public static func quit(bundleID: String?, timeout: TimeInterval = 30) async -> Bool {
        let running = instances(bundleID: bundleID)
        guard !running.isEmpty else { return true }
        running.forEach { _ = $0.terminate() }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !isRunning(bundleID: bundleID) { return true }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return !isRunning(bundleID: bundleID)
    }

    /// Reopens an app in the background, without stealing focus.
    public static func reopen(path: String) async {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        _ = try? await NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: configuration)
    }
}
