// swift-tools-version: 6.0
//
// QuantumContentFilter — the image content classifier of ADR 0008 (Freepik/nsfw_image_detector, MIT, EVA02-B/14 @448), MLX Swift.
//
// A package of its own, inside the QuantumKit directory, because it is the one part of the Kit that links MLX:
//   - QuantumKit's root package stays free of external dependencies (QuantumStore & co.: Foundation/CryptoKit only), so
//     QuantumPublish, QMC and every consumer that does not classify images resolve and build no mlx-swift;
//   - a SwiftPM product links all of its targets, so the classifier cannot be a second target of the `QuantumSafety`
//     product (ADR 0008 Amendment 2) without every app that wants the input guard linking MLX too.
// Consumers add `.package(path: ".../QuantumKit/ContentFilter")` next to their existing mlx-swift pin (same exact version).
import PackageDescription

let package = Package(
    name: "QuantumContentFilter",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "QuantumContentFilter", targets: ["QuantumContentFilter"]),
        .executable(name: "content-filter-cli", targets: ["ContentFilterCLI"]),
    ],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.33.0"),
    ],
    targets: [
        .target(
            name: "QuantumContentFilter",
            dependencies: [
                .product(name: "MLX", package: "mlx-swift"),
            ]
        ),
        // Scores a manifest of images (parity / drift measurements): `content-filter-cli score <weights dir|file> <manifest.jsonl> <out.json>`.
        .executableTarget(
            name: "ContentFilterCLI",
            dependencies: [
                "QuantumContentFilter",
                .product(name: "MLX", package: "mlx-swift"),
            ]
        ),
        .testTarget(
            name: "ContentFilterTests",
            dependencies: [
                "QuantumContentFilter",
                .product(name: "MLX", package: "mlx-swift"),
            ],
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
