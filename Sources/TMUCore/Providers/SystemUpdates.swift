import Foundation

/// macOS and Apple system component updates, through `softwareupdate`.
public enum SystemUpdates {
    public struct Pending: Hashable, Sendable {
        /// The identifier `softwareupdate --install` takes.
        public var label: String
        public var title: String
        public var version: String?
        public var needsRestart: Bool
    }

    public struct SystemError: LocalizedError {
        public var message: String
        public var errorDescription: String? { message }
    }

    static let tool = "/usr/sbin/softwareupdate"

    public static func pending() async throws -> [Pending] {
        let result = await Shell.run(tool, ["--list"], timeout: 300)
        // softwareupdate writes its listing across both streams depending on the macOS version.
        let output = result.stdout + "\n" + result.stderr
        guard result.ok || output.contains("No new software available") else {
            throw SystemError(message: result.failureSummary)
        }
        return parse(output)
    }

    /// Parses listings of the form:
    ///
    ///     * Label: macOS Sequoia 15.3.1-24D70
    ///         Title: macOS Sequoia 15.3.1, Version: 15.3.1, Size: 6235920KiB, Recommended: YES, Action: restart,
    static func parse(_ output: String) -> [Pending] {
        var updates: [Pending] = []
        var label: String?

        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if let range = line.range(of: "Label:"), line.hasPrefix("*") {
                label = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
                continue
            }
            guard let current = label, line.hasPrefix("Title:") else { continue }
            label = nil

            let fields = parseFields(line)
            updates.append(Pending(
                label: current,
                title: fields["Title"] ?? current,
                version: fields["Version"].flatMap { $0.isEmpty ? nil : $0 },
                // "restart" or "shut down": either way the Mac goes down to finish it.
                needsRestart: ["restart", "shut"].contains { fields["Action"]?.lowercased().hasPrefix($0) == true }
            ))
        }
        return updates
    }

    /// Splits `Title: A, B, Version: 1, Action: restart,` into fields. Titles can contain commas, so
    /// the line is cut at the known field names rather than at every comma.
    private static func parseFields(_ line: String) -> [String: String] {
        let keys = ["Title", "Version", "Size", "Recommended", "Action"]
        var positions: [(key: String, range: Range<String.Index>)] = []
        for key in keys {
            let marker = key == "Title" ? "Title: " : ", \(key): "
            if let range = line.range(of: marker) { positions.append((key, range)) }
        }
        positions.sort { $0.range.lowerBound < $1.range.lowerBound }

        var fields: [String: String] = [:]
        for (index, position) in positions.enumerated() {
            let end = index + 1 < positions.count ? positions[index + 1].range.lowerBound : line.endIndex
            var value = line[position.range.upperBound..<end].trimmingCharacters(in: .whitespaces)
            while value.hasSuffix(",") { value.removeLast() }
            fields[position.key] = value.trimmingCharacters(in: .whitespaces)
        }
        return fields
    }

    /// Installs updates that do not need a restart, in one run so the password is asked for once.
    public static func install(
        labels: [String], askpass: [String: String], onLine: @escaping @Sendable (String) -> Void
    ) async -> ShellResult {
        var arguments = ["-A", "--", tool, "--install", "--agree-to-license"]
        arguments.append(contentsOf: labels)
        return await Shell.run("/usr/bin/sudo", arguments, environment: askpass, onLine: onLine)
    }

    public static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.Software-Update-Settings.extension")!
}
