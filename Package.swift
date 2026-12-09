// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Mizanu",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "MizanuCore", targets: ["MizanuCore"]),
        .executable(name: "Mizanu", targets: ["MizanuApp"])
    ],
    targets: [
        .target(
            name: "MizanuCore",
            path: "Sources/MizanuCore",
            linkerSettings: [
                .linkedFramework("CoreServices"),
                .linkedFramework("Foundation")
            ]
        ),
        .executableTarget(
            name: "MizanuApp",
            dependencies: ["MizanuCore"],
            path: "Sources/MizanuApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("UserNotifications"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .testTarget(
            name: "MizanuCoreTests",
            dependencies: ["MizanuCore"],
            path: "Tests/MizanuCoreTests"
        )
    ]
)
