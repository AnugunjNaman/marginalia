// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MarginaliaUI",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "DesignSystem", targets: ["DesignSystem"]),
        .library(name: "AppState", targets: ["AppState"]),
        .library(name: "LibraryUI", targets: ["LibraryUI"]),
        .library(name: "StudioUI", targets: ["StudioUI"]),
    ],
    dependencies: [
        .package(path: "../MarginaliaCore"),
        .package(url: "https://github.com/mgriebling/SwiftMath", from: "1.7.0"),
    ],
    targets: [
        .target(name: "DesignSystem", dependencies: ["MarginaliaCore", "SwiftMath"]),
        .target(name: "AppState", dependencies: ["MarginaliaCore"]),
        .target(name: "LibraryUI", dependencies: ["DesignSystem", "AppState"]),
        .target(name: "StudioUI", dependencies: ["DesignSystem", "AppState"]),
        .testTarget(name: "StudioUITests", dependencies: ["StudioUI", "AppState", "MarginaliaCore"]),
        .testTarget(name: "LibraryUITests", dependencies: ["LibraryUI", "DesignSystem", "AppState", "MarginaliaCore"]),
    ],
    swiftLanguageModes: [.v6]
)
