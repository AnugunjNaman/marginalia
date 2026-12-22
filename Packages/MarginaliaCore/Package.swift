// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MarginaliaCore",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [.library(name: "MarginaliaCore", targets: ["MarginaliaCore"])],
    targets: [
        .target(name: "MarginaliaCore"),
        .testTarget(name: "MarginaliaCoreTests", dependencies: ["MarginaliaCore"]),
    ],
    swiftLanguageModes: [.v6]
)
