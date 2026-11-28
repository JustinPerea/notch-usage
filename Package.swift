// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "NotchUsage",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(name: "NotchUsage", path: "Sources/NotchUsage"),
        .testTarget(
            name: "NotchUsageTests",
            dependencies: ["NotchUsage"],
            path: "Tests/NotchUsageTests",
        ),
    ]
)
