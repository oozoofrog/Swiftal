// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SwiftalOrbit",
    platforms: [.iOS(.v26), .tvOS(.v26), .visionOS(.v26)],
    dependencies: [.package(name: "Swiftal", path: "../..")],
    targets: [
        .executableTarget(name: "Orbit", dependencies: [.product(name: "Swiftal", package: "Swiftal")],
                          path: "Sources")
    ]
)
