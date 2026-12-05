// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "QuantumKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "QuantumStore", targets: ["QuantumStore"])
    ],
    targets: [
        .target(name: "QuantumStore"),
        .testTarget(
            name: "QuantumStoreTests",
            dependencies: ["QuantumStore"],
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
