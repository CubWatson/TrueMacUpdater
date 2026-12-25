import Foundation
import Security

/// What an app bundle's code signature says about who made it.
///
/// This only *reads* the signature. It does not prove the bundle is intact; `codesign --verify`
/// does that, and the installer runs it on every download before trusting what is read here.
public struct CodeSignature: Hashable, Sendable {
    /// The Apple Developer team that signed the bundle. Nil for unsigned and ad-hoc signed code.
    public var teamID: String?
    /// The identifier inside the signature, normally the bundle identifier.
    public var identifier: String?
    /// The hash that identifies this exact signed copy. Two bundles with the same one have the
    /// same contents.
    public var uniqueHash: Data?

    public init(teamID: String?, identifier: String?, uniqueHash: Data? = nil) {
        self.teamID = teamID
        self.identifier = identifier
        self.uniqueHash = uniqueHash
    }

    /// Reads the signature of the bundle (or executable) at `path`. Returns nil when the path
    /// isn't something that can carry a signature.
    public static func read(at path: String) -> CodeSignature? {
        var code: SecStaticCode?
        let url = URL(fileURLWithPath: path) as CFURL
        guard SecStaticCodeCreateWithPath(url, SecCSFlags(), &code) == errSecSuccess, let code else {
            return nil
        }
        var information: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(code, flags, &information) == errSecSuccess,
              let values = information as? [String: Any] else { return nil }

        func text(_ key: CFString) -> String? {
            guard let value = values[key as String] as? String else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return CodeSignature(
            teamID: text(kSecCodeInfoTeamIdentifier),
            identifier: text(kSecCodeInfoIdentifier),
            uniqueHash: values[kSecCodeInfoUnique as String] as? Data)
    }

    /// Proves who signed the bundle at `path`, but **not** that its contents are intact, which
    /// would mean reading all of them. Enough to tell whose an installed app is on every check;
    /// never enough to install something (`isSigned`).
    ///
    /// Links are followed first: the system refuses to validate a program through one.
    static func isMade(at path: String, byTeam team: String) -> Bool {
        validates((path as NSString).resolvingSymlinksInPath, team: team, flags: kSecCSDoNotValidateExecutable | kSecCSDoNotValidateResources)
    }

    /// True when `text` has the form of an Apple Developer team identifier.
    public static func isTeamID(_ text: String) -> Bool {
        text.count == 10 && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    /// Proves that the bundle at `path` is intact **and** signed with a certificate Apple issued
    /// to `team`.
    ///
    /// This is the check that matters. The team identifier `read(at:)` returns is a text field
    /// inside the signature, written by whoever signed the bundle: an ad-hoc signature can carry
    /// any team it likes, and `codesign --verify` accepts it. A certificate chain ending at Apple
    /// with that team in it cannot be made up. The whole bundle is validated, nested code and
    /// every architecture included.
    public static func isSigned(at path: String, byTeam team: String) -> Bool {
        validates(path, team: team, flags: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
    }

    private static func validates(_ path: String, team: String, flags: UInt32) -> Bool {
        guard isTeamID(team) else { return false }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, SecCSFlags(), &code) == errSecSuccess,
              let code else { return false }
        var requirement: SecRequirement?
        let text = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        guard SecRequirementCreateWithString(text as CFString, SecCSFlags(), &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: flags), requirement) == errSecSuccess
    }
}

public extension URL {
    /// True for an ordinary `https` web address. Anything TrueMacUpdater opens or downloads on the
    /// say-so of a feed, a catalog or a cache must pass this: never `http`, `file`, or an app's
    /// own URL scheme.
    var isSecureWeb: Bool {
        guard scheme?.lowercased() == "https", let host, host.contains("."), !host.hasPrefix(".") else { return false }
        return user == nil && password == nil
    }
}
