// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "LuminaApp",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .executable(name: "LuminaApp", targets: ["LuminaApp"]),
        .executable(name: "LuminaUpdater", targets: ["LuminaUpdater"])
    ],
    targets: [
        .executableTarget(name: "LuminaUpdater"),
        .testTarget(name: "LuminaAppTests", dependencies: ["LuminaApp"]),
        .executableTarget(
            name: "LuminaApp",
            path: "Sources/LuminaApp"
        )
    ]
)
