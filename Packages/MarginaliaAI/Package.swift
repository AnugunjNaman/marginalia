// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MarginaliaAI",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [.library(name: "MarginaliaAI", targets: ["MarginaliaAI"])],
    dependencies: [.package(path: "../MarginaliaCore")],
    targets: [
        .target(name: "MarginaliaAI", dependencies: ["MarginaliaCore"]),
        .testTarget(name: "MarginaliaAITests", dependencies: ["MarginaliaAI"]),
    ],
    swiftLanguageModes: [.v6]
)
