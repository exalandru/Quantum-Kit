import Foundation

/// Production store root: the App Group container (ADR 0001). Tests must never call this (it creates
/// the container in the user's Library); `ModelStore` takes an injected root.
public enum StoreLocation {
    public static func appGroup(_ groupID: String) throws -> URL {
        guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) else {
            throw StoreError.noAppGroup(groupID)
        }
        return url
    }
}

/// Fetches the catalogue (spec §3) and persists it with rollback protection (spec §4.1).
public struct CatalogueClient: Sendable {
    public static let maxBytes = 16 * 1024 * 1024

    public let repo: String
    public let revision: String
    public let path: String

    public init(repo: String = "quantum-suite/quantum-catalog", revision: String = "main", path: String = "catalog.json") {
        self.repo = repo; self.revision = revision; self.path = path
    }

    /// Fetches, checks (canonical bytes, schema, validation, rollback) and caches the catalogue.
    public func refresh(store: ModelStore, transport: any BlobTransport) async throws -> Catalogue {
        let url = try HuggingFaceURL.resolveDataset(repo: repo, revision: revision, path: path)
        let response = try await transport.fetch(url, from: 0)
        guard response.startOffset == 0 else { throw StoreError.integrity("unexpected start offset \(response.startOffset)") }
        var data = Data()
        for try await chunk in response.body {
            data.append(chunk)
            guard data.count <= Self.maxBytes else { throw StoreError.integrity("catalogue longer than \(Self.maxBytes) bytes") }
            try Task.checkCancellation()
        }
        try Task.checkCancellation()
        let catalogue = try Self.decodeCanonical(data)
        let digest = CanonicalJSON.sha256Hex(data)

        try await store.locked {
            var info = try store.readInfoLocked()
            if let have = info.lastCatalogSequence {
                if catalogue.sequence < have { throw StoreError.catalogueRollback(have: have, got: catalogue.sequence) }
                if catalogue.sequence == have && info.lastCatalogSha256 != digest { throw StoreError.catalogueConflict }
            }
            try AtomicFile.write(data, to: store.rootLayout.catalogJSON)
            info.lastCatalogSequence = catalogue.sequence
            info.lastCatalogSha256 = digest
            try store.writeInfoLocked(info)
        }
        return catalogue
    }

    /// The last accepted catalogue (`catalog.json`), or nil when none was accepted yet.
    public func cached(store: ModelStore) async throws -> Catalogue? {
        let url = store.rootLayout.catalogJSON
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url) else { throw StoreError.corrupt(path: url.path) }
        return try Self.decodeCanonical(data)
    }

    private static func decodeCanonical(_ data: Data) throws -> Catalogue {
        let tree: JSONValue
        do { tree = try JSONValue(jsonData: data) } catch { throw StoreError.notCanonical }
        guard CanonicalJSON.encode(tree) == data else { throw StoreError.notCanonical }
        let catalogue = try Catalogue.decode(from: data)
        try catalogue.validate()
        return catalogue
    }
}
