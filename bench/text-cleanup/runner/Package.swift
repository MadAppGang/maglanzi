// swift-tools-version: 6.0
import PackageDescription

// Sources/LocalText is a link to the app's own engine, so the bench measures the code the app runs.
let package = Package(name: "runner", platforms: [.macOS(.v14)], targets: [
    .binaryTarget(name: "llama",
                  url: "https://github.com/ggml-org/llama.cpp/releases/download/b12859/llama-b12859-xcframework.zip",
                  checksum: "de76875e8dca4e47fb9d99d3d1c6dd37c266b80d91aaeb35978b0a3f8283a01f"),
    .target(name: "LocalText", dependencies: ["llama"], exclude: ["LICENSE.llama"]),
    .executableTarget(name: "runner", dependencies: ["LocalText"]),
], swiftLanguageModes: [.v5])
