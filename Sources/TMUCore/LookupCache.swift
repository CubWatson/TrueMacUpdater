import Foundation

/// A small on-disk memory for answers that are slow or impolite to ask for on every check
/// (which GitHub repository an app belongs to, a repository's newest release).
///
/// It only ever holds public facts about software, never anything about the person or the Mac
/// beyond the bundle identifiers of installed apps, and it lives in the caches folder, so macOS
/// or the owner can delete it at any time without losing anything.
final class LookupCache: @unchecked Sendable {
    static let shared = LookupCache(
        file: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TrueMacUpdater/lookups.json"))

    /// What TrueMacUpdater itself installed, so the same update isn't offered twice. Kept with the
    /// settings, not the caches: forgetting it brings back updates that are already installed.
    static let installs = LookupCache(
        file: Settings.supportDirectory.appendingPathComponent("installs.json"), keepFor: 5 * 365 * 24 * 3600)

    private struct Entry: Codable {
        var value: String
        var date: Date
    }

    private let file: URL
    private let lock = NSLock()
    private var entries: [String: Entry]?
    private let keepFor: TimeInterval

    /// - Parameter keepFor: Entries older than this are dropped. A month, for lookups.
    init(file: URL, keepFor: TimeInterval = 30 * 24 * 3600) {
        self.file = file
        self.keepFor = keepFor
    }

    /// The remembered value for `key`, if it was stored less than `maxAge` seconds ago.
    func value(_ key: String, maxAge: TimeInterval) -> String? {
        lock.lock(); defer { lock.unlock() }
        loadIfNeeded()
        guard let entry = entries?[key], Date().timeIntervalSince(entry.date) < maxAge else { return nil }
        return entry.value
    }

    func set(_ key: String, _ value: String) {
        lock.lock(); defer { lock.unlock() }
        loadIfNeeded()
        entries?[key] = Entry(value: value, date: Date())
        guard let entries, let data = try? JSONEncoder().encode(entries) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    private func loadIfNeeded() {
        guard entries == nil else { return }
        var loaded = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
        let cutoff = Date().addingTimeInterval(-keepFor)
        loaded = loaded.filter { $0.value.date > cutoff }
        entries = loaded
    }
}
