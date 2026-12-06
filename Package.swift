// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "QuantumKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "QuantumStore", targets: ["QuantumStore"]),
        .library(name: "QuantumUI", targets: ["QuantumUI"]),
    ],
    targets: [
        .target(name: "QuantumStore"),
        .target(
            name: "QuantumUI",
            resources: [.copy("Resources/tokens.css")]
        ),
        .executableTarget(
            name: "QuantumStoreTestHelper",
            dependencies: ["QuantumStore"]
        ),
        .executableTarget(
            name: "QuantumUIGallery",
            dependencies: ["QuantumUI"]
        ),
        .testTarget(
            name: "QuantumStoreTests",
            dependencies: ["QuantumStore", "QuantumStoreTestHelper"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "QuantumUITests",
            dependencies: ["QuantumUI"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
