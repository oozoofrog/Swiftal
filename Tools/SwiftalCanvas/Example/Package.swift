// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "CanvasExample",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [.library(name: "CanvasExample", targets: ["CanvasExample"])],
    dependencies: [.package(name: "Swiftal", path: "../../..")],
    targets: [
        .target(name: "CanvasExample", dependencies: [.product(name: "Swiftal", package: "Swiftal")], path: "Sources")
    ]
)
