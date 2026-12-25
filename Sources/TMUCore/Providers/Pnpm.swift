import Foundation

/// Command-line tools installed with `pnpm add -g`, and pnpm itself when it is installed on its own.
public struct Pnpm: Sendable {
    public let pnpm: String
    /// pnpm's own folder, where its global packages and their commands live.
    let home: String

    public struct Pending: Hashable, Sendable {
        public var package: String
        public var installed: String
        public var latest: String
    }

    public struct PnpmError: LocalizedError {
        public var message: String
        public var errorDescription: String? { message }
    }

    /// Finds pnpm, but only on a Mac where it has installed something globally. Merely having the
    /// command (corepack puts one next to every Node) means nothing, and running that one could
    /// start a download.
    public static func locate() -> Pnpm? {
        let home = ProcessInfo.processInfo.environment["PNPM_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? NSHomeDirectory() + "/Library/pnpm"
        return locate(home: home)
    }

    static func locate(home: String) -> Pnpm? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: home + "/global") else { return nil }
        // pnpm 11 and later keep commands in `bin`, earlier versions in the folder itself.
        let own = [home + "/bin/pnpm", home + "/pnpm"].first(where: fm.isExecutableFile(atPath:))
        return (own ?? Shell.locate("pnpm")).map { Pnpm(pnpm: $0, home: home) }
    }

    /// pnpm refuses global installs unless its command folder is on the PATH, which it is not for
    /// an app opened from the Finder.
    private var environment: [String: String] {
        let path = Shell.baseEnvironment()["PATH"] ?? ""
        return ["PNPM_HOME": home, "PATH": "\(home)/bin:\(home):\(path)"]
    }

    /// Runs pnpm in its own folder: in a project's folder it would follow that project's settings,
    /// down to switching to the pnpm version the project asks for.
    private func run(
        _ arguments: [String], timeout: TimeInterval? = nil, onLine: (@Sendable (String) -> Void)? = nil
    ) async -> ShellResult {
        await Shell.run(pnpm, arguments, environment: environment, directory: home, timeout: timeout, onLine: onLine)
    }

    /// Every global package and its installed version.
    public func installed() async throws -> [String: String] {
        let result = await run(["ls", "-g", "--depth=0", "--json"], timeout: 60)
        guard result.ok, let packages = Self.parseInstalled(result.stdout) else {
            throw PnpmError(message: result.ok ? "pnpm returned output TrueMacUpdater could not read." : result.failureSummary)
        }
        return packages
    }

    static func parseInstalled(_ json: String) -> [String: String]? {
        guard let folders = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]] else { return nil }
        var packages: [String: String] = [:]
        for folder in folders {
            for (name, value) in folder["dependencies"] as? [String: Any] ?? [:] {
                if let version = (value as? [String: Any])?["version"] as? String { packages[name] = version }
            }
        }
        return packages
    }

    /// The packages in `installed` that have a newer version.
    public func outdated(_ installed: [String: String]) async throws -> [Pending] {
        guard !installed.isEmpty else { return [] }
        // Exits 1 when something is outdated; that is not an error.
        let result = await run(["outdated", "-g", "--format", "json"], timeout: 120)
        guard result.timedOut == nil else { throw PnpmError(message: result.failureSummary) }
        let pending = try Self.parseOutdated(result.stdout)
        // pnpm installed by its own script is recorded as a local file, which `outdated` passes
        // over without a word. Its newest version has to be asked for separately.
        guard let itself = installed.keys.first(where: Self.isPnpm), !pending.contains(where: { $0.package == itself }),
              let current = installed[itself] else { return pending }
        let latest = try await Self.latestPnpm()
        guard Version(current) < Version(latest) else { return pending }
        return (pending + [Pending(package: itself, installed: current, latest: latest)]).sorted { $0.package < $1.package }
    }

    static func parseOutdated(_ json: String) throws -> [Pending] {
        guard let root = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            throw PnpmError(message: "pnpm returned output TrueMacUpdater could not read.")
        }
        // A failure is reported in the same place as the packages.
        if let error = root["error"] as? [String: Any], error["current"] == nil {
            throw PnpmError(message: error["message"] as? String ?? "pnpm reported an error.")
        }
        return root.compactMap { name, value -> Pending? in
            guard let info = value as? [String: Any],
                  let current = info["current"] as? String, let latest = info["latest"] as? String,
                  Version(current) < Version(latest) else { return nil }
            return Pending(package: name, installed: current, latest: latest)
        }
        .sorted { $0.package < $1.package }
    }

    static func isPnpm(_ package: String) -> Bool { ["pnpm", "@pnpm/exe"].contains(package) }

    private static func latestPnpm() async throws -> String {
        let request = URLRequest(url: URL(string: "https://registry.npmjs.org/pnpm/latest")!, timeoutInterval: 20)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let version = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["version"] as? String else {
            throw PnpmError(message: "The npm registry didn’t say which pnpm version is the newest.")
        }
        return version
    }

    public func update(_ package: String, onLine: @escaping @Sendable (String) -> Void) async -> ShellResult {
        // pnpm won't install itself like any other package.
        await run(Self.isPnpm(package) ? ["self-update"] : ["add", "-g", "\(package)@latest"], onLine: onLine)
    }
}
