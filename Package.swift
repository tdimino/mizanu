// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DiskGuard",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "DiskGuardCore", targets: ["DiskGuardCore"]),
        .executable(name: "DiskGuard", targets: ["DiskGuardApp"])
    ],
    targets: [
        .target(
            name: "DiskGuardCore",
            path: "Sources/DiskGuardCore",
            linkerSettings: [
                .linkedFramework("CoreServices"),
                .linkedFramework("Foundation")
            ]
        ),
        .executableTarget(
            name: "DiskGuardApp",
            dependencies: ["DiskGuardCore"],
            path: "Sources/DiskGuardApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("UserNotifications"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .testTarget(
            name: "DiskGuardCoreTests",
            dependencies: ["DiskGuardCore"],
            path: "Tests/DiskGuardCoreTests"
        )
    ]
)
