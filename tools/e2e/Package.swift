// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "e2e", platforms: [.macOS(.v26)],
    dependencies: ["Core", "Store", "Sources", "AI", "Engine"].map { .package(path: "../../Packages/Marginalia\($0)") },
    targets: [.executableTarget(name: "e2e", dependencies: ["Core", "Store", "Sources", "AI", "Engine"].map { .product(name: "Marginalia\($0)", package: "Marginalia\($0)") })],
    swiftLanguageModes: [.v6]
)
