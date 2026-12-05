import Foundation

/// Paths of the store (spec §4). Metadata lives under `root`; `blobs/` and `tmp/` under `blobRoot`
/// (equal to `root` unless the blobs were relocated).
public struct StoreLayout: Sendable, Hashable {
    public let root: URL
    public let blobRoot: URL

    public init(root: URL, blobRoot: URL? = nil) {
        self.root = root
        self.blobRoot = blobRoot ?? root
    }

    public var storeJSON: URL { root.appendingPathComponent("store.json") }
    public var lockFile: URL { root.appendingPathComponent("store.lock") }
    public var catalogJSON: URL { root.appendingPathComponent("catalog.json") }
    public var installsJSON: URL { root.appendingPathComponent("installs.json") }
    public var manifestsDir: URL { root.appendingPathComponent("manifests", isDirectory: true) }
    public var leasesDir: URL { root.appendingPathComponent("leases", isDirectory: true) }
    public var blobsDir: URL { blobRoot.appendingPathComponent("blobs/sha256", isDirectory: true) }
    public var tmpDir: URL { blobRoot.appendingPathComponent("tmp", isDirectory: true) }

    public func manifestURL(modelId: String, variant: Variant, release: Int) -> URL {
        manifestsDir.appendingPathComponent(modelId, isDirectory: true)
            .appendingPathComponent(variant.rawValue, isDirectory: true)
            .appendingPathComponent("\(release).json")
    }
}
