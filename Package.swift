// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TrueLine",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "TrueLine", targets: ["TrueLine"]),
        .library(name: "TrueLineKit", targets: ["TrueLineKit"]),
    ],
    targets: [
        // Pure-Swift SIP / SDP / RTP / audio engine. No third-party dependencies.
        .target(
            name: "TrueLineKit",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // The macOS app (SwiftUI + AppKit).
        .executableTarget(
            name: "TrueLine",
            dependencies: ["TrueLineKit"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // A local SIP server with an echo test and a bot, for trying TrueLine without a provider.
        .executableTarget(
            name: "trueline-demo",
            dependencies: ["TrueLineKit"],
            path: "Sources/TrueLineDemo",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "TrueLineKitTests",
            dependencies: ["TrueLineKit"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "TrueLineTests",
            dependencies: ["TrueLine"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
