// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "usage-ring",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "usage-ring", path: "Sources"),
    ]
)
