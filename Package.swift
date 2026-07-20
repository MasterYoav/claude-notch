// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ClaudeNotch",
    platforms: [.macOS(.v14)],   // @Observable, .spring(response:dampingFraction:), contentTransition
    targets: [
        .executableTarget(
            name: "ClaudeNotch",
            path: "Sources/ClaudeNotch",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
