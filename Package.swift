// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "SSHTunnel",
    defaultLocalization: "en",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "SSHTunnel",
            path: "Sources/SSHTunnel",
            resources: [.process("Resources")]
        ),
        .testTarget(
            name: "SSHTunnelTests",
            dependencies: ["SSHTunnel"],
            path: "Tests/SSHTunnelTests"
        ),
    ]
)
