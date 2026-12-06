import Foundation
import QuantumStore

/// Identifies one installable unit: a variant of a model.
public struct ModelKey: Sendable, Hashable {
    public var modelId: String
    public var variant: Variant
    public init(modelId: String, variant: Variant) { self.modelId = modelId; self.variant = variant }
}

/// The distinct blobs (digest → bytes) an installed manifest references.
public struct InstalledBlobs: Sendable, Hashable {
    public var modelId: String
    public var variant: Variant
    public var release: Int
    public var blobs: [String: Int64]

    public init(modelId: String, variant: Variant, release: Int, blobs: [String: Int64]) {
        self.modelId = modelId; self.variant = variant; self.release = release; self.blobs = blobs
    }

    public init(manifest m: ModelManifest) {
        var blobs: [String: Int64] = [:]
        for c in m.components.values { for f in c.files { blobs[f.sha256] = f.bytes } }
        for f in m.files.values { blobs[f.sha256] = f.bytes }
        self.init(modelId: m.modelId, variant: m.variant, release: m.release, blobs: blobs)
    }

    public var key: ModelKey { ModelKey(modelId: modelId, variant: variant) }
    public var bytes: Int64 { blobs.values.reduce(0, +) }

    /// Reads the manifest of every installed model from the store. Unreadable manifests are skipped.
    public static func load(layout: StoreLayout, installs: Installs) -> [InstalledBlobs] {
        installs.installed.compactMap { e in
            let url = layout.manifestURL(modelId: e.modelId, variant: e.variant, release: e.release)
            guard let data = try? Data(contentsOf: url), let m = try? ModelManifest.decode(from: data) else { return nil }
            return InstalledBlobs(manifest: m)
        }
    }
}

public enum StorageMath {
    /// Bytes deleted by removing `keys`: blobs of the removed variants that no remaining variant references.
    public static func bytesFreed(removing keys: Set<ModelKey>, installed: [InstalledBlobs]) -> Int64 {
        var kept = Set<String>()
        for m in installed where !keys.contains(m.key) { kept.formUnion(m.blobs.keys) }
        var freed: [String: Int64] = [:]
        for m in installed where keys.contains(m.key) {
            for (digest, bytes) in m.blobs where !kept.contains(digest) { freed[digest] = bytes }
        }
        return freed.values.reduce(0, +)
    }
}

/// Name and free space of the volume holding the blobs.
public struct VolumeInfo: Sendable, Hashable {
    public var name: String?
    public var freeBytes: Int64?
    public init(name: String?, freeBytes: Int64?) { self.name = name; self.freeBytes = freeBytes }

    public static func read(at url: URL) -> VolumeInfo {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeNameKey])
        return VolumeInfo(name: values?.volumeName, freeBytes: values?.volumeAvailableCapacityForImportantUsage)
    }
}
