import Foundation

/// Globally installed npm packages (command-line tools installed with `npm install -g`).
public struct Npm: Sendable {
    public let npm: String

    public static func locate() -> Npm? {
        Shell.locate("npm").map(Npm.init(npm:))
    }

    public init(npm: String) { self.npm = npm }

    public struct Pending: Hashable, Sendable {
        public var package: String
        public var installed: String
        public var latest: String
    }

    public struct NpmError: LocalizedError {
        public var message: String
        public var errorDescription: String? { message }
    }

    /// True when this npm belongs to a Homebrew-installed Node, in which case Homebrew updates
    /// npm itself and TrueMacUpdater must not fight it.
    var isManagedByHomebrew: Bool {
        let node = ((npm as NSString).deletingLastPathComponent as NSString).appendingPathComponent("node")
        return [npm, node].contains { path in
            let resolved = (path as NSString).resolvingSymlinksInPath
            return resolved.contains("/Cellar/") || resolved.contains("/homebrew/")
        }
    }

    public func globalPackageCount() async -> Int {
        let result = await Shell.run(npm, ["ls", "-g", "--depth=0", "--json"], timeout: 60)
        guard let root = try? JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any],
              let dependencies = root["dependencies"] as? [String: Any] else { return 0 }
        return dependencies.keys.filter { !isBundled($0) }.count
    }

    public func outdated() async throws -> [Pending] {
        // `npm outdated` exits 1 when something is outdated; that is not an error.
        let result = await Shell.run(npm, ["outdated", "-g", "--json"], timeout: 120)
        let text = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            if result.ok || result.status == 1 { return [] }
            throw NpmError(message: result.failureSummary)
        }
        guard let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw NpmError(message: "npm returned output TrueMacUpdater could not read.")
        }
        if let error = root["error"] as? [String: Any] {
            throw NpmError(message: error["summary"] as? String ?? "npm reported an error.")
        }
        return Self.parseOutdated(root).filter { !isBundled($0.package) }
    }

    static func parseOutdated(_ root: [String: Any]) -> [Pending] {
        root.compactMap { name, value -> Pending? in
            guard let info = value as? [String: Any],
                  let current = info["current"] as? String,
                  let latest = info["latest"] as? String,
                  Version(current) < Version(latest) else { return nil }
            return Pending(package: name, installed: current, latest: latest)
        }
        .sorted { $0.package < $1.package }
    }

    /// True for a package that came with Homebrew's Node and is updated with it.
    ///
    /// npm always is. corepack used to be; Node 25 and later don't include it, so a corepack
    /// found there was installed with `npm install -g`, and only npm will ever update it. Where
    /// its files really are tells the two apart.
    func isBundled(_ package: String) -> Bool {
        guard isManagedByHomebrew else { return false }
        if package == "npm" { return true }
        guard package == "corepack" else { return false }
        let prefix = ((npm as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
        let folder = (prefix as NSString).appendingPathComponent("lib/node_modules/\(package)")
        return (folder as NSString).resolvingSymlinksInPath.contains("/Cellar/")
    }

    public func update(_ package: String, onLine: @escaping @Sendable (String) -> Void) async -> ShellResult {
        await Shell.run(npm, ["install", "-g", "\(package)@latest"], onLine: onLine)
    }
}
