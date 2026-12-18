// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WhisperSub",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "WhisperSub", targets: ["WhisperSub"])
    ],
    dependencies: [
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", from: "0.9.0")
    ],
    targets: [
        // Official Google AI Edge LiteRT-LM v0.21.0 macOS binary (avoids cloning the 528 MB monorepo history)
        .binaryTarget(
            name: "CLiteRTLM_mac",
            url: "https://github.com/google-ai-edge/LiteRT-LM/releases/download/v0.21.0/CLiteRTLM_mac.xcframework.zip",
            checksum: "66eaa42dd57674203788a013d002fc6ac16da82a2608b84ebe25f98ac5da224e"
        ),
        .executableTarget(
            name: "WhisperSub",
            dependencies: [
                .product(name: "WhisperKit", package: "WhisperKit"),
                .target(name: "CLiteRTLM_mac")
            ],
            path: "Sources/WhisperSub",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("Cocoa"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("AVKit"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreML"),
                .linkedFramework("QuartzCore")
            ]
        )
    ]
)
