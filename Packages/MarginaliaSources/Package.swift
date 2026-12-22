// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MarginaliaSources",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [.library(name: "MarginaliaSources", targets: ["MarginaliaSources"])],
    dependencies: [
        .package(path: "../MarginaliaCore"),
        .package(url: "https://github.com/scinfu/SwiftSoup", from: "2.8.0"),
    ],
    targets: [
        .target(name: "MarginaliaSources", dependencies: ["MarginaliaCore", "SwiftSoup"]),
        .testTarget(name: "MarginaliaSourcesTests", dependencies: ["MarginaliaSources"], resources: [.copy("Fixtures")]),
    ],
    swiftLanguageModes: [.v6]
)
