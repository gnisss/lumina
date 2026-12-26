// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "LuminaApp",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .executable(name: "LuminaApp", targets: ["LuminaApp"]),
        .executable(name: "LuminaCollectorHost", targets: ["LuminaCollectorHost"]),
        .executable(name: "LuminaUpdater", targets: ["LuminaUpdater"])
    ],
    targets: [
        .target(name: "CollectorBridge"),
        .executableTarget(name: "LuminaCollectorHost", dependencies: ["CollectorBridge"]),
        .executableTarget(name: "LuminaUpdater"),
        .testTarget(name: "LuminaAppTests", dependencies: ["LuminaApp", "CollectorBridge"]),
        .executableTarget(
            name: "LuminaApp",
            dependencies: ["CollectorBridge"],
            path: "Sources/LuminaApp"
        )
    ]
)
