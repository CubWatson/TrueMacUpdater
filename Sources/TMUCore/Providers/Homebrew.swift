import Foundation

/// Talks to the `brew` command.
public struct Homebrew: Sendable {
    public let brew: String

    public static func locate() -> Homebrew? {
        Shell.locate("brew").map(Homebrew.init(brew:))
    }

    public init(brew: String) { self.brew = brew }

    public struct Outdated: Sendable {
        public struct Entry: Sendable {
            public var name: String
            public var installed: String
            public var current: String
            public var pinned: Bool
        }
        public var formulae: [Entry]
        public var casks: [Entry]
    }

    public struct BrewError: LocalizedError {
        public var message: String
        public var errorDescription: String? { message }
    }

    /// Refreshes Homebrew's package lists. A failure here is not fatal: the previous lists still work.
    public func refresh(onLine: (@Sendable (String) -> Void)? = nil) async -> ShellResult {
        await Shell.run(brew, ["update", "--quiet"], timeout: 300, onLine: onLine)
    }

    /// Everything Homebrew considers outdated. Casks that update themselves are included, because
    /// Homebrew can't know whether they already did; the caller checks the version on disk.
    public func outdated() async throws -> Outdated {
        let result = await Shell.run(brew, ["outdated", "--json=v2", "--greedy-auto-updates"], timeout: 180)
        guard result.ok else { throw BrewError(message: result.failureSummary) }
        return try Self.parseOutdated(result.stdout)
    }

    static func parseOutdated(_ json: String) throws -> Outdated {
        // brew can print notices before the JSON; the document starts at the first brace.
        guard let start = json.firstIndex(of: "{"),
              let root = try JSONSerialization.jsonObject(with: Data(json[start...].utf8)) as? [String: Any]
        else { throw BrewError(message: "Homebrew returned output TrueMacUpdater could not read.") }

        func entries(_ key: String) -> [Outdated.Entry] {
            (root[key] as? [[String: Any]] ?? []).compactMap { item in
                guard let name = item["name"] as? String,
                      let current = item["current_version"] as? String else { return nil }
                let installed: String
                if let list = item["installed_versions"] as? [String] {
                    installed = list.last ?? ""
                } else {
                    installed = item["installed_versions"] as? String ?? ""
                }
                return Outdated.Entry(name: name, installed: installed, current: current,
                                      pinned: item["pinned"] as? Bool ?? false)
            }
        }
        return Outdated(formulae: entries("formulae"), casks: entries("casks"))
    }

    public func installedCasks() async -> [String] {
        await list(["list", "--cask", "-1"])
    }

    /// The `.app` file names each installed cask puts in Applications, asked of Homebrew itself
    /// so that casks from other taps, and a Mac where the public catalog didn't load, are covered.
    public func installedCaskApps() async -> [String: [String]] {
        let result = await Shell.run(brew, ["info", "--cask", "--json=v2", "--installed"], timeout: 180)
        guard result.ok else { return [:] }
        return Self.parseInstalledCaskApps(result.stdout)
    }

    static func parseInstalledCaskApps(_ json: String) -> [String: [String]] {
        guard let start = json.firstIndex(of: "{"),
              let root = try? JSONSerialization.jsonObject(with: Data(json[start...].utf8)) as? [String: Any],
              let casks = root["casks"] as? [[String: Any]] else { return [:] }
        var apps: [String: [String]] = [:]
        for cask in casks {
            guard let token = cask["token"] as? String else { continue }
            var names: [String] = []
            for artifact in cask["artifacts"] as? [[String: Any]] ?? [] {
                if let list = artifact["app"] as? [Any] {
                    names += CaskCatalog.installedAppNames(list, outerTarget: artifact["target"] as? String)
                }
            }
            apps[token] = names
        }
        return apps
    }

    public func installedFormulae() async -> [String] {
        await list(["list", "--formula", "-1"])
    }

    private func list(_ arguments: [String]) async -> [String] {
        let result = await Shell.run(brew, arguments, timeout: 60)
        guard result.ok else { return [] }
        return result.stdout.split(whereSeparator: \.isNewline).map(String.init)
    }

    public func upgradeFormula(_ name: String, onLine: @escaping @Sendable (String) -> Void) async -> ShellResult {
        await Shell.run(brew, ["upgrade", "--formula", name], onLine: onLine)
    }

    public func upgradeCask(
        _ token: String, askpass: [String: String], onLine: @escaping @Sendable (String) -> Void
    ) async -> ShellResult {
        // --greedy: upgrade even if the cask is marked as self-updating; TrueMacUpdater already confirmed
        // from the version on disk that it has not updated itself.
        await Shell.run(brew, ["upgrade", "--cask", "--greedy", token], environment: askpass, onLine: onLine)
    }

    /// Installs a cask over an app that was installed by hand. From then on Homebrew tracks the app.
    public func adoptCask(
        _ token: String, askpass: [String: String], onLine: @escaping @Sendable (String) -> Void
    ) async -> ShellResult {
        await Shell.run(brew, ["install", "--cask", "--force", token], environment: askpass, onLine: onLine)
    }
}
