import Foundation

/// A loosely-structured software version that can be ordered.
///
/// App versions follow no single standard (`1.2.3`, `2026.48.1`, `1.25b`, `3.0-rc2`, `v4`), so this
/// compares them the way Homebrew does: split into numeric and text parts and compare part by part.
///
/// Rules, in order of precedence for a pair of parts:
/// - number vs number: numeric order (`1.10` > `1.9`).
/// - missing vs number: equal when the number is zero (`1.2` == `1.2.0`), otherwise the longer wins.
/// - pre-release marker (`alpha`, `beta`, `rc`, `dev`, `pre`, or `a1`/`b2`) sorts *below* nothing at all,
///   so `2.0-beta` < `2.0`.
/// - zeros just before a pre-release marker are ignored, so `1.2.0-beta` == `1.2-beta`.
/// - any other text sorts *above* nothing (`1.25b` > `1.25`) and below a number.
public struct Version: Comparable, Hashable, CustomStringConvertible, Sendable {
    public let raw: String
    private let parts: [Part]

    enum Part: Hashable, Sendable {
        case number(String)          // digits with leading zeros removed; never empty
        case prerelease(Int)         // rank: dev < alpha < beta < pre < rc
        case text(String)
    }

    public init(_ string: String) {
        raw = string.trimmingCharacters(in: .whitespacesAndNewlines)
        parts = Self.tokenize(raw)
    }

    public var description: String { raw }

    /// True when the string contains at least one number, i.e. it can meaningfully be ordered.
    public var isComparable: Bool {
        parts.contains { if case .number = $0 { return true } else { return false } }
    }

    public static func == (lhs: Version, rhs: Version) -> Bool { compare(lhs, rhs) == 0 }
    public static func < (lhs: Version, rhs: Version) -> Bool { compare(lhs, rhs) < 0 }

    public func hash(into hasher: inout Hasher) {
        // Trailing zeros are insignificant, so they must not affect the hash.
        var trimmed = parts
        while case .number("0")? = trimmed.last { trimmed.removeLast() }
        hasher.combine(trimmed)
    }

    // MARK: - Parsing

    private static let prereleaseRanks: [String: Int] = [
        "dev": 0, "nightly": 0, "snapshot": 0,
        "alpha": 1, "beta": 2, "pre": 3, "preview": 3, "rc": 4,
    ]

    private static func tokenize(_ string: String) -> [Part] {
        var text = string.lowercased()
        if text.hasPrefix("v"), text.dropFirst().first?.isNumber == true { text.removeFirst() }

        // Split into runs of digits and runs of letters; everything else is a separator.
        var runs: [(value: String, isNumber: Bool, joinedToNext: Bool)] = []
        var current = ""
        var currentIsNumber = false

        func close(joined: Bool) {
            guard !current.isEmpty else { return }
            runs.append((current, currentIsNumber, joined))
            current = ""
        }

        for character in text {
            let isDigit = character.isASCII && character.isNumber
            let isLetter = character.isLetter
            guard isDigit || isLetter else { close(joined: false); continue }
            if !current.isEmpty, isDigit != currentIsNumber { close(joined: true) }
            if current.isEmpty { currentIsNumber = isDigit }
            current.append(character)
        }
        close(joined: false)

        let parts = runs.map { run -> Part in
            if run.isNumber {
                let stripped = String(run.value.drop { $0 == "0" })
                return .number(stripped.isEmpty ? "0" : stripped)
            }
            if let rank = prereleaseRanks[run.value] { return .prerelease(rank) }
            // A bare "a"/"b" only means alpha/beta when a number is glued to it ("1.0b2").
            if run.joinedToNext, run.value == "a" { return .prerelease(1) }
            if run.joinedToNext, run.value == "b" { return .prerelease(2) }
            return .text(run.value)
        }
        // "1.2.0-beta" and "1.2-beta" are the same version, as "1.2.0" and "1.2" are.
        guard let marker = parts.firstIndex(where: { if case .prerelease = $0 { return true } else { return false } }) else {
            return parts
        }
        var end = marker
        while end > 1, parts[end - 1] == .number("0") { end -= 1 }
        return Array(parts[..<end] + parts[marker...])
    }

    // MARK: - Ordering

    private static func compare(_ lhs: Version, _ rhs: Version) -> Int {
        let count = max(lhs.parts.count, rhs.parts.count)
        for index in 0..<count {
            let left = index < lhs.parts.count ? lhs.parts[index] : nil
            let right = index < rhs.parts.count ? rhs.parts[index] : nil
            let result = compare(left, right)
            if result != 0 { return result }
        }
        return 0
    }

    private static func compare(_ lhs: Part?, _ rhs: Part?) -> Int {
        switch (lhs, rhs) {
        case (nil, nil):
            return 0
        case let (.number(a)?, .number(b)?):
            if a.count != b.count { return a.count < b.count ? -1 : 1 }
            return a == b ? 0 : (a < b ? -1 : 1)
        case let (.prerelease(a)?, .prerelease(b)?):
            return a == b ? 0 : (a < b ? -1 : 1)
        case let (.text(a)?, .text(b)?):
            return a == b ? 0 : (a < b ? -1 : 1)

        case let (.number(a)?, nil): return a == "0" ? 0 : 1
        case (.prerelease?, nil): return -1
        case (.text?, nil): return 1
        case (nil, _?): return -compare(rhs, lhs)

        case (.number?, .prerelease?), (.number?, .text?): return 1
        case (.text?, .prerelease?): return 1
        case (.prerelease?, .number?), (.text?, .number?), (.prerelease?, .text?): return -1
        }
    }
}
