// swift-tools-version: 6.0
import PackageDescription

let swift5: [SwiftSetting] = [.swiftLanguageMode(.v5)]

let package = Package(
    name: "TrueMacUpdater",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "TMUCore", targets: ["TMUCore"]),
        .executable(name: "tmu", targets: ["tmu"]),
        .executable(name: "TMUApp", targets: ["TMUApp"]),
        .executable(name: "tmu-selftest", targets: ["TMUSelfTest"]),
    ],
    targets: [
        // Everything that finds and installs updates. No UI.
        .target(name: "TMUCore", swiftSettings: swift5),
        // Command-line front end.
        .executableTarget(name: "tmu", dependencies: ["TMUCore"], swiftSettings: swift5),
        // SwiftUI front end (bundled into TrueMacUpdater.app by Scripts/build-app.sh).
        .executableTarget(name: "TMUApp", dependencies: ["TMUCore"], swiftSettings: swift5),
        // Dependency-free test runner: `swift run tmu-selftest`.
        // (XCTest / Swift Testing need full Xcode; this runs with just the Command Line Tools.)
        .executableTarget(name: "TMUSelfTest", dependencies: ["TMUCore"], swiftSettings: swift5),
    ]
)
