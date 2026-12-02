// swift-tools-version: 6.0
import PackageDescription

// Runs speech models through the app's own code, from the native package next door.
let package = Package(name: "runner", platforms: [.macOS(.v14)],
    dependencies: [.package(path: "../../../native")],
    targets: [.executableTarget(name: "runner", dependencies: [.product(name: "MolanziVoice", package: "native")])],
    swiftLanguageModes: [.v5])
