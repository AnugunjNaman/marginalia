// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MarginaliaEngine",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [.library(name: "MarginaliaEngine", targets: ["MarginaliaEngine"])],
    dependencies: [.package(path: "../MarginaliaCore")],
    targets: [
        .target(name: "MarginaliaEngine", dependencies: ["MarginaliaCore"]),
        .testTarget(name: "MarginaliaEngineTests", dependencies: ["MarginaliaEngine", "MarginaliaCore"]),
    ],
    swiftLanguageModes: [.v6]
)
