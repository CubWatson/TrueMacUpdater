// Signs TrueMacUpdater's release archives, so installed copies can verify an update really
// came from the person who holds the key before they install it.
//
//   swift Scripts/release-signing.swift keygen        create the private key (once) and print the public key
//   swift Scripts/release-signing.swift public        print the public key again
//   swift Scripts/release-signing.swift sign <file>   write <file>.sig
//
// The private key lives OUTSIDE the repository, at ~/.config/truemacupdater/release-signing.key,
// readable only by you. Never commit it or paste it anywhere. Back it up: if it is lost, copies of
// the app that are already installed can no longer update themselves, because nothing new can be
// signed in a way they accept. The public key is not secret; it is compiled into the app
// (SelfUpdate.publicKey).
import CryptoKit
import Foundation

let keyURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".config/truemacupdater/release-signing.key")

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func loadKey() -> Curve25519.Signing.PrivateKey {
    guard let text = try? String(contentsOf: keyURL, encoding: .utf8),
          let data = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)),
          let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data) else {
        fail("No signing key at \(keyURL.path). Create one with: swift Scripts/release-signing.swift keygen")
    }
    return key
}

let arguments = Array(CommandLine.arguments.dropFirst())

switch arguments.first {
case "keygen":
    if FileManager.default.fileExists(atPath: keyURL.path) {
        print("A key already exists at \(keyURL.path); leaving it alone.")
    } else {
        let key = Curve25519.Signing.PrivateKey()
        try FileManager.default.createDirectory(
            at: keyURL.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        // Create the file already locked down, rather than writing it and tightening it afterwards.
        guard FileManager.default.createFile(
            atPath: keyURL.path, contents: Data(key.rawRepresentation.base64EncodedString().utf8),
            attributes: [.posixPermissions: 0o600]) else { fail("Could not write \(keyURL.path)") }
        print("Created \(keyURL.path). Back this file up somewhere safe.")
    }
    print("Public key: \(loadKey().publicKey.rawRepresentation.base64EncodedString())")

case "public":
    print(loadKey().publicKey.rawRepresentation.base64EncodedString())

case "sign":
    guard arguments.count == 2 else { fail("usage: release-signing.swift sign <file>") }
    let file = URL(fileURLWithPath: arguments[1])
    guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { fail("Cannot read \(file.path)") }
    let signature = try loadKey().signature(for: data).base64EncodedString()
    let output = URL(fileURLWithPath: file.path + ".sig")
    try Data((signature + "\n").utf8).write(to: output)
    print("Wrote \(output.path)")

default:
    fail("usage: release-signing.swift keygen | public | sign <file>")
}
