// swift-tools-version: 6.0
import PackageDescription

// Swift Build 6.4.4 can inline its empty test anchor on Windows, dropping
// the test DLL from the optimized runner. Keep it in the test module.
let windowsTestSettings: [SwiftSetting] = [
    .unsafeFlags(["-disable-cmo"], .when(platforms: [.windows], configuration: .release))
]

// The same sample sources run against the native Swiftal host on each platform.
let asterProduct = Product.executable(name: "Aster", targets: ["Aster"])
let asterTarget = Target.executableTarget(name: "Aster", dependencies: ["Swiftal"], path: "Samples/Aster/Sources")
let asterTests = Target.testTarget(name: "AsterTests", dependencies: ["Aster", "Swiftal"],
                                   swiftSettings: windowsTestSettings)
let earthProduct = Product.executable(name: "EarthStory", targets: ["EarthStory"])
let earthTarget = Target.executableTarget(
    name: "EarthStory", dependencies: ["Swiftal"], path: "Samples/EarthStory",
    exclude: ["Tools", "README.md", "EarthStory.xcodeproj"],
    sources: ["Sources"],
    resources: [.copy("Resources/Relief.bin"), .copy("Resources/Paleogeography.bin"),
                .copy("Resources/Drift.bin"), .copy("Resources/Globe.shader"), .copy("Resources/MapCredits.txt")]
)
let earthTests = Target.testTarget(name: "EarthStoryTests", dependencies: ["EarthStory", "Swiftal"],
                                   swiftSettings: windowsTestSettings)

#if os(Windows)
let package = Package(
    name: "Swiftal",
    products: [
        .library(name: "Swiftal", targets: ["Swiftal"]),
        .library(name: "SwiftalCore", targets: ["SwiftalCore"]),
        .library(name: "SwiftalDSL", targets: ["SwiftalDSL"]),
        .executable(name: "SwiftalDemo", targets: ["SwiftalDemo"]),
        asterProduct,
        earthProduct
    ],
    targets: [
        .target(name: "CSwiftalWin32", linkerSettings: [.linkedLibrary("user32"), .linkedLibrary("gdi32"),
            .linkedLibrary("d3d11"), .linkedLibrary("dxgi"), .linkedLibrary("d3dcompiler")]),
        .target(name: "SwiftalCore", dependencies: ["CSwiftalWin32"]),
        .target(name: "SwiftalDSL", dependencies: ["SwiftalCore"]),
        .target(name: "Swiftal", dependencies: ["SwiftalCore", "SwiftalDSL", "CSwiftalWin32"],
                exclude: ["SwiftalHost.swift"]),
        .executableTarget(name: "SwiftalDemo", dependencies: ["Swiftal"], path: "Sources/WindowsDemo"),
        asterTarget,
        asterTests,
        earthTarget,
        earthTests,
        .testTarget(name: "SwiftalDSLTests", dependencies: ["SwiftalCore", "SwiftalDSL"],
                    swiftSettings: windowsTestSettings),
        .testTarget(name: "SwiftalWindowsTests", dependencies: ["Swiftal"],
                    swiftSettings: windowsTestSettings)
    ]
)
#else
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
        asterProduct,
        earthProduct,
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
        asterTarget,
        asterTests,
        earthTarget,
        earthTests,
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
#endif
