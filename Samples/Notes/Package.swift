// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SwiftalNotes",
    platforms: [.macOS(.v26)],
    dependencies: [.package(name: "Swiftal", path: "../..")],
    targets: [
        .executableTarget(name: "Notes", dependencies: [.product(name: "Swiftal", package: "Swiftal")]),
        .testTarget(name: "NotesTests", dependencies: ["Notes"])
    ]
)
