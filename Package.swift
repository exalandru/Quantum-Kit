// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "QuantumKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "QuantumStore", targets: ["QuantumStore"]),
        .library(name: "QuantumUI", targets: ["QuantumUI"]),
        .library(name: "QuantumModels", targets: ["QuantumModels"]),
        .library(name: "QuantumRewriting", targets: ["QuantumRewriting"]),
        .library(name: "QuantumSafety", targets: ["QuantumSafety"]),
        .library(name: "QuantumUpdates", targets: ["QuantumUpdates"]),
    ],
    targets: [
        .target(name: "QuantumStore"),
        // Foundation only (no SwiftUI, no MLX): the rewriter logic both engines and both apps share.
        .target(name: "QuantumRewriting"),
        // Foundation only: Stylus's minors-safety input guard (layer 1), a port of QuantumStylus/guard/guard.py with its terms.json as a resource.
        .target(name: "QuantumSafety", resources: [.copy("Resources/terms.json")]),
        // Foundation only (no AppKit, no SwiftUI): the "update available" check (fetch, parse, compare, throttle) and Portal detection
        // that every suite app shares. A product of its own so QME, which has no model store, can take it without QuantumStore/QuantumUI.
        .target(name: "QuantumUpdates"),
        .target(
            name: "QuantumUI",
            resources: [.copy("Resources/tokens.css")]
        ),
        .target(
            name: "QuantumModels",
            dependencies: ["QuantumStore", "QuantumUI", "QuantumUpdates"],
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
            dependencies: ["QuantumModels", "QuantumStore", "QuantumUpdates"]
        ),
        .testTarget(
            name: "QuantumRewritingTests",
            dependencies: ["QuantumRewriting"]
        ),
        .testTarget(
            name: "QuantumSafetyTests",
            dependencies: ["QuantumSafety"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "QuantumUpdatesTests",
            dependencies: ["QuantumUpdates"]
        ),
        .testTarget(
            name: "QuantumUITests",
            dependencies: ["QuantumUI"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
