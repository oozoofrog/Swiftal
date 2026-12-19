// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Swiftal",
    platforms: [
        .macOS(.v14), .iOS(.v17), .tvOS(.v17), .visionOS(.v1)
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
            linkerSettings: [
                .linkedFramework("AppKit", .when(platforms: [.macOS])),
                .linkedFramework("CoreText"),
                .linkedFramework("CoreGraphics")
            ]
        ),
        .target(
            name: "SwiftalDSL",
            dependencies: ["SwiftalCore"]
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
