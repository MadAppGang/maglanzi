// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Molanzi",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Molanzi", targets: ["MolanziApp"]),
               // For the benches in bench/, which run models with the app's own code.
               .library(name: "MolanziVoice", targets: ["MolanziVoice", "MolanziCore"])],
    dependencies: [
        .package(url: "https://github.com/teunlao/swift-ai-sdk", exact: "0.20.0")
    ],
    targets: [
        // Speech recognition on this Mac's GPU. The bindings in Sources/TranscribeCpp come from the same release.
        .binaryTarget(name: "CTranscribe",
                      url: "https://github.com/handy-computer/transcribe.cpp/releases/download/v0.5.2/TranscribeCpp.xcframework.zip",
                      checksum: "7ce0c29c923bcd7e3b081d2f884e425c14aabc222fb27a530dead28e8e675615"),
        .target(name: "TranscribeCpp", dependencies: ["CTranscribe"],
                exclude: ["README.md", "LICENSE", "LICENSE.ggml", "LICENSE.miniz", "LICENSE.silero_vad"],
                linkerSettings: [.linkedLibrary("c++"), .linkedLibrary("z"), .linkedFramework("Accelerate"),
                                 .linkedFramework("Foundation"), .linkedFramework("Metal"), .linkedFramework("MetalKit")]),
        // Text models on this Mac's GPU.
        .binaryTarget(name: "llama",
                      url: "https://github.com/ggml-org/llama.cpp/releases/download/b12859/llama-b12859-xcframework.zip",
                      checksum: "de76875e8dca4e47fb9d99d3d1c6dd37c266b80d91aaeb35978b0a3f8283a01f"),
        .target(name: "LocalText", dependencies: ["llama"], exclude: ["LICENSE.llama"]),
        .target(name: "MolanziCore"),
        .target(name: "MolanziVoice", dependencies: ["MolanziCore", "TranscribeCpp", "LocalText"] + [
            "SwiftAISDK", "AISDKProvider", "AISDKProviderUtils", "OpenAIProvider", "AnthropicProvider", "GoogleProvider", "GroqProvider",
            "DeepgramProvider", "ElevenLabsProvider", "MistralProvider", "OpenAICompatibleProvider"
        ].map { .product(name: $0, package: "swift-ai-sdk") }),
        .executableTarget(name: "MolanziApp", dependencies: ["MolanziCore", "MolanziVoice"]),
        .testTarget(name: "MolanziCoreTests", dependencies: ["MolanziCore"]),
        .testTarget(name: "MolanziVoiceTests", dependencies: ["MolanziVoice", "LocalText", "MolanziCore", .product(name: "AISDKProvider", package: "swift-ai-sdk")]),
        .testTarget(name: "MolanziAppTests", dependencies: ["MolanziApp", "MolanziCore", "MolanziVoice"]),
    ],
    swiftLanguageModes: [.v5]
)
