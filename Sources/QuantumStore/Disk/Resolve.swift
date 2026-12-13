import Foundation

/// The result of `ModelStore.resolve`: logical path → blob URL for every file of the manifest.
public struct ResolvedModel: Sendable {
    public let manifest: ModelManifest
    public let manifestSha256: String
    /// Component and auxiliary files.
    public let allFiles: [String: URL]

    public func url(for logicalPath: String) throws -> URL {
        guard let u = allFiles[logicalPath] else { throw StoreError.unknownPath(logicalPath) }
        return u
    }
}

extension ModelManifest {
    /// Every (logical path, bytes, sha256) of the manifest: component files (incl. `from`) and `files`.
    var allFileRecords: [(path: String, bytes: Int64, sha256: String)] {
        var out: [(String, Int64, String)] = []
        for name in components.keys.sorted() {
            for f in components[name]!.files { out.append((f.path, f.bytes, f.sha256)) }
        }
        for path in files.keys.sorted() { out.append((path, files[path]!.bytes, files[path]!.sha256)) }
        return out
    }
}

extension ModelStore {
    /// Reads an installed manifest file: its bytes must hash to `expectedSha256`; a newer schema major, or a manifest that
    /// `requires.storeClient` above this client's, is `updateRequired` (for that model only); anything else that does not
    /// decode is `corrupt`.
    static func loadManifest(at url: URL, expectedSha256: String) throws -> ModelManifest {
        guard let bytes = try? Data(contentsOf: url), CanonicalJSON.sha256Hex(bytes) == expectedSha256 else {
            throw StoreError.corrupt(path: url.path)
        }
        let manifest: ModelManifest
        do { manifest = try ModelManifest.decode(from: bytes) } catch let e as StoreError { throw e } catch {
            throw StoreError.corrupt(path: url.path)
        }
        try StoreClient.require(manifest)
        return manifest
    }

    /// Picks the highest installed release ≥ the app's `minRelease` for (modelId, variant), adds it to
    /// this process's lease and returns the blob URLs (spec §5.2). Selection, manifest check and lease
    /// write happen under the store lock, so GC cannot interleave.
    public func resolve(modelId: String, variant: Variant, app: String) async throws -> ResolvedModel {
        let id = bundleId
        return try await lockedBlobs { layout in
            let installs = try Self.readInstalls(layout.installsJSON)
            guard let req = installs.requirements.first(where: {
                $0.app == app && $0.modelId == modelId && $0.variant == variant
            }) else { throw StoreError.notRequired(app: app, modelId: modelId, variant: variant) }
            guard let entry = installs.installed
                .filter({ $0.modelId == modelId && $0.variant == variant && $0.release >= req.minRelease })
                .max(by: { $0.release < $1.release })
            else { throw StoreError.notInstalled(modelId: modelId, variant: variant, minRelease: req.minRelease) }

            let path = layout.manifestURL(modelId: modelId, variant: variant, release: entry.release)
            let manifest = try Self.loadManifest(at: path, expectedSha256: entry.manifestSha256)

            var files: [String: URL] = [:]
            for r in manifest.allFileRecords { files[r.path] = try BlobStore(layout: layout).url(for: r.sha256) }
            try LeaseFiles.update(layout, bundleId: id) { $0.manifests.append(entry.manifestSha256) }
            return ResolvedModel(manifest: manifest, manifestSha256: entry.manifestSha256, allFiles: files)
        }
    }

    /// Removes ONE occurrence of the resolved manifest from this process's lease.
    public func release(_ resolved: ResolvedModel) async throws {
        let layout = self.layout, id = bundleId
        try await locked {
            try LeaseFiles.update(layout, bundleId: id) { LeaseFiles.remove([resolved.manifestSha256], from: &$0.manifests) }
        }
    }
}
