// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AppUpdater",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "AppUpdater", targets: ["AppUpdater"]),
        .library(name: "AppUpdaterSparkle", targets: ["AppUpdaterSparkle"]),
    ],
    dependencies: [.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1")],
    targets: [
        .target(name: "AppUpdater"),
        .target(name: "AppUpdaterSparkle", dependencies: ["AppUpdater", .product(name: "Sparkle", package: "Sparkle")]),
        .executableTarget(name: "UpdaterPreview", dependencies: ["AppUpdater"], path: "Sample"),
        .executableTarget(name: "ReleaseCheck", dependencies: ["AppUpdater"], path: "ReleaseCheck"),
        .executableTarget(name: "QuitProbe", dependencies: ["AppUpdater"], path: "QuitProbe"),
        .testTarget(name: "AppUpdaterTests", dependencies: ["AppUpdater", "QuitProbe"]),
        .testTarget(name: "AppUpdaterSparkleTests", dependencies: ["AppUpdaterSparkle"]),
    ]
)
