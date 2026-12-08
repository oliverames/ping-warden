// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "PingWardenCore",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(name: "PingWardenCore", targets: ["PingWardenCore"])
    ],
    targets: [
        .target(
            name: "PingWardenCore",
            path: "PingWarden/PingWarden/Core"
        ),
        .testTarget(
            name: "PingWardenCoreTests",
            dependencies: ["PingWardenCore"],
            path: "Tests/PingWardenCoreTests"
        )
    ]
)
