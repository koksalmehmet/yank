// swift-tools-version:6.0
import PackageDescription

// Keep package targets under Sources so llbuild does not scan unrelated files and symlinks.
let package = Package(
    name: "YankCore",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "YankCore", targets: ["YankCore"]),
        .library(name: "YankCloudKitSync", targets: ["YankCloudKitSync"]),
        .library(name: "YankSync", targets: ["YankSync"]),
        .library(name: "YankServerSync", targets: ["YankServerSync"]),
        .executable(name: "yank-sync-selftest", targets: ["YankSyncSelfTest"])
    ],
    targets: [
        .target(
            name: "YankCore",
            // An unconditional dependency keeps YankSync in YankServerSync's build order.
            dependencies: ["YankSync"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "YankCloudKitSync",
            dependencies: ["YankCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "YankSync",
            swiftSettings: [.swiftLanguageMode(.v6)],
            linkerSettings: [
                .linkedLibrary("bcrypt", .when(platforms: [.windows])),
                .linkedLibrary("crypt32", .when(platforms: [.windows]))
            ]
        ),
        .executableTarget(
            name: "YankSyncSelfTest",
            dependencies: ["YankSync"],
            path: "Sources/YankSyncSelfTest",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "YankServerSync",
            dependencies: ["YankCore", "YankSync"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "YankCoreTests",
            dependencies: ["YankCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "YankCloudKitSyncTests",
            dependencies: ["YankCore", "YankCloudKitSync"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "YankSyncTests",
            dependencies: ["YankSync"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        )
    ]
)
