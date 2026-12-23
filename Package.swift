// swift-tools-version: 6.2
import PackageDescription

/// Only for targets without heavy nonisolated async work: such a function would run on its caller, often the main actor.
let nonisolatedNonsending: [SwiftSetting] = [.enableUpcomingFeature("NonisolatedNonsendingByDefault")]

let package = Package(
    name: "Swiftal",
    platforms: [
        .macOS(.v26), .iOS(.v26), .tvOS(.v26), .visionOS(.v26)
    ],
    products: [
        .library(name: "Swiftal", targets: ["Swiftal"]),
        .library(name: "SwiftalPreview", targets: ["SwiftalPreview"]),
        .library(name: "SwiftalCore", targets: ["SwiftalCore"]),
        .library(name: "SwiftalDSL", targets: ["SwiftalDSL"]),
        .library(name: "SwiftalMetal", targets: ["SwiftalMetal"]),
        .executable(name: "SwiftalDemo", targets: ["SwiftalDemo"]),
        .executable(name: "SwiftalBench", targets: ["SwiftalBench"])
    ],
    targets: [
        .target(
            name: "SwiftalCore",
            swiftSettings: nonisolatedNonsending,
            linkerSettings: [
                .linkedFramework("AppKit", .when(platforms: [.macOS])),
                .linkedFramework("CoreText"),
                .linkedFramework("CoreGraphics")
            ]
        ),
        .target(
            name: "SwiftalDSL",
            dependencies: ["SwiftalCore"],
            swiftSettings: nonisolatedNonsending
        ),
        .target(
            name: "SwiftalMetal",
            dependencies: ["SwiftalCore"],
            exclude: ["compile-shaders.sh"],
            resources: [
                .copy("Resources/SwiftalShaders.metal"),
                .copy("Resources/SwiftalShaders.metallib")
            ],
            linkerSettings: [
                .linkedFramework("Metal"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("AppKit", .when(platforms: [.macOS])),
                .linkedFramework("CoreText"),
                .linkedFramework("CoreGraphics")
            ]
        ),
        .target(
            name: "Swiftal",
            dependencies: ["SwiftalCore", "SwiftalDSL", "SwiftalMetal"],
            linkerSettings: [
                .linkedFramework("AppKit", .when(platforms: [.macOS])),
                .linkedFramework("Metal")
            ]
        ),
        .target(
            name: "SwiftalPreview",
            dependencies: ["Swiftal"]
        ),
        .executableTarget(
            name: "SwiftalDemo",
            dependencies: ["Swiftal"],
            linkerSettings: [
                .linkedFramework("AppKit", .when(platforms: [.macOS])),
                .linkedFramework("Metal")
            ]
        ),
        .executableTarget(
            name: "SwiftalBench",
            dependencies: ["Swiftal", "SwiftalPreview"]
        ),
        .testTarget(
            name: "SwiftalDSLTests",
            dependencies: ["SwiftalCore", "SwiftalDSL"]
        ),
        .testTarget(
            name: "SwiftalMetalTests",
            dependencies: ["SwiftalCore", "SwiftalMetal", "SwiftalDSL"]
        ),
        .testTarget(
            name: "SwiftalPreviewTests",
            dependencies: ["SwiftalPreview"]
        ),
        .testTarget(
            name: "SwiftalTests",
            dependencies: ["Swiftal"]
        )
    ]
)
