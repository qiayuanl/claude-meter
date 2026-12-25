// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ClaudeMeter",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "ClaudeMeter"),
        .testTarget(name: "ClaudeMeterTests", dependencies: ["ClaudeMeter"]),
    ]
)
