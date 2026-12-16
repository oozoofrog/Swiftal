// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SwiftalOrbit",
    platforms: [.iOS(.v17), .tvOS(.v17), .visionOS(.v1)],
    dependencies: [.package(name: "Swiftal", path: "../..")],
    targets: [
        .executableTarget(name: "Orbit", dependencies: [.product(name: "Swiftal", package: "Swiftal")],
                          path: "Sources")
    ]
)
