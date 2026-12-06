// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "QuantumKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "QuantumStore", targets: ["QuantumStore"]),
        .library(name: "QuantumUI", targets: ["QuantumUI"]),
        .library(name: "QuantumModels", targets: ["QuantumModels"]),
    ],
    targets: [
        .target(name: "QuantumStore"),
        .target(
            name: "QuantumUI",
            resources: [.copy("Resources/tokens.css")]
        ),
        .target(
            name: "QuantumModels",
            dependencies: ["QuantumStore", "QuantumUI"],
            resources: [.copy("Resources/img")]
        ),
        .executableTarget(
            name: "QuantumStoreTestHelper",
            dependencies: ["QuantumStore"]
        ),
        .executableTarget(
            name: "QuantumUIGallery",
            dependencies: ["QuantumUI", "QuantumModels", "QuantumStore"]
        ),
        .testTarget(
            name: "QuantumStoreTests",
            dependencies: ["QuantumStore", "QuantumStoreTestHelper"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "QuantumModelsTests",
            dependencies: ["QuantumModels", "QuantumStore"]
        ),
        .testTarget(
            name: "QuantumUITests",
            dependencies: ["QuantumUI"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
