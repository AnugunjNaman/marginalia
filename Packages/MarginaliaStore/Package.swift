// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MarginaliaStore",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [.library(name: "MarginaliaStore", targets: ["MarginaliaStore"])],
    dependencies: [
        .package(path: "../MarginaliaCore"),
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.0.0"),
    ],
    targets: [
        .target(name: "MarginaliaStore", dependencies: ["MarginaliaCore", .product(name: "GRDB", package: "GRDB.swift")]),
        .testTarget(name: "MarginaliaStoreTests", dependencies: ["MarginaliaStore"]),
    ],
    swiftLanguageModes: [.v6]
)
