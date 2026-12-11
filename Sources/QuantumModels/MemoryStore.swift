import Foundation
import QuantumStore

/// In-memory network for tests, previews and the gallery: serves registered URLs (honours `Range`), can drop the
/// connection, pause a body mid-way or go "offline". Never touches the real network.
public final class MemoryTransport: BlobTransport, @unchecked Sendable {
    public struct Offline: Error, Equatable { public init() {} }
    public struct Call: Equatable, Sendable { public var url: String; public var offset: Int64 }

    private let lock = NSLock()
    private var resources: [String: Data] = [:]
    private var _calls: [Call] = []
    private var _offline = false
    private var pauseAfter: [String: Int64] = [:]
    private var failAfter: [String: Int64] = [:]
    private var _chunkDelayNs: UInt64 = 0
    public var chunkSize = 64 * 1024

    public init() {}
    public func register(_ url: String, _ data: Data) { lock.withLock { resources[url] = data } }
    public var calls: [Call] { lock.withLock { _calls } }
    public func calls(to url: String) -> [Call] { calls.filter { $0.url == url } }
    public func resetCalls() { lock.withLock { _calls = [] } }
    /// Every fetch throws `Offline` while set.
    public var offline: Bool { get { lock.withLock { _offline } } set { lock.withLock { _offline = newValue } } }
    /// After `n` body bytes, the body waits until the consumer cancels (one-shot).
    public func pauseOnce(_ url: String, afterBytes n: Int64) { lock.withLock { pauseAfter[url] = n } }
    /// After `n` body bytes the stream throws (one-shot).
    public func failOnce(_ url: String, afterBytes n: Int64) { lock.withLock { failAfter[url] = n } }
    public func setChunkDelay(milliseconds: Int) { lock.withLock { _chunkDelayNs = UInt64(milliseconds) * 1_000_000 } }

    public func fetch(_ url: URL, from offset: Int64) async throws -> TransportResponse {
        let key = url.absoluteString
        let (data, off, pause, fail, delay, chunk) = try lock.withLock { () -> (Data, Bool, Int64?, Int64?, UInt64, Int) in
            _calls.append(Call(url: key, offset: offset))
            if _offline { throw Offline() }
            guard let d = resources[key] else { throw StoreError.http(404) }
            return (d, true, pauseAfter.removeValue(forKey: key), failAfter.removeValue(forKey: key), _chunkDelayNs, chunkSize)
        }
        _ = off
        let start = Int(min(offset, Int64(data.count)))
        let body = data.subdata(in: start..<data.count)
        let stream = AsyncThrowingStream<Data, Error> { c in
            let producer = Task {
                var served = 0
                while served < body.count {
                    if let fail, Int64(served) >= fail { c.finish(throwing: Offline()); return }
                    if let pause, Int64(served) >= pause {
                        try? await Task.sleep(for: .seconds(600)); c.finish(); return
                    }
                    var end = min(served + chunk, body.count)
                    if let fail { end = min(end, Int(fail)) }
                    if let pause { end = min(end, Int(pause)) }
                    c.yield(body.subdata(in: served..<end))
                    served = end
                    if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
                }
                if let fail, Int64(served) >= fail { c.finish(throwing: Offline()); return }
                c.finish()
            }
            c.onTermination = { _ in producer.cancel() }
        }
        return TransportResponse(startOffset: Int64(start), totalLength: Int64(data.count), body: stream)
    }
}

/// Builds catalogue entries, manifests and blobs on a `MemoryTransport` (tests, previews, gallery).
public final class MemoryCatalogue: @unchecked Sendable {
    public struct File: Sendable {
        public var remote: String, logical: String, component: String?, data: Data
        public init(remote: String, logical: String, component: String?, data: Data) {
            self.remote = remote; self.logical = logical; self.component = component; self.data = data
        }
    }
    public struct VariantSpec: Sendable {
        public var variant: Variant
        public var files: [File]
        /// Size the catalogue states for the variant (what the sheet shows); nil = the real total of `files`.
        public var catalogueBytes: Int64?
        public init(variant: Variant, files: [File], catalogueBytes: Int64? = nil) {
            self.variant = variant; self.files = files; self.catalogueBytes = catalogueBytes
        }
    }

    public static let repo = "quantum-suite/Fake-Quantum-MLX"
    public static let revision = String(repeating: "a", count: 40)
    public let transport: MemoryTransport
    public private(set) var entries: [CatalogueEntry] = []
    public private(set) var sequence = 1

    public init(transport: MemoryTransport) { self.transport = transport }

    public static func fileURL(_ remote: String) -> String {
        "https://huggingface.co/\(repo)/resolve/\(revision)/\(remote)"
    }

    /// Deterministic filler bytes.
    public static func pattern(_ count: Int, seed: UInt8) -> Data {
        var d = Data(count: count)
        for i in 0..<count { d[i] = UInt8(truncatingIfNeeded: i &* 31 &+ Int(seed) &* 7 &+ (i >> 8)) }
        return d
    }

    /// Adds a model with the given variants; registers manifests and files on the transport.
    @discardableResult
    public func add(modelId: String, displayName: String, license: License, category: String? = nil, kind: String? = nil,
                    release: Int = 1, variants: [VariantSpec]) throws -> CatalogueEntry {
        var refs: [String: CatalogueVariant] = [:]
        for spec in variants {
            var components: [String: ComponentManifest] = [:]
            var aux: [String: AuxiliaryFile] = [:]
            var total: Int64 = 0
            for f in spec.files {
                let digest = CanonicalJSON.sha256Hex(f.data)
                transport.register(Self.fileURL(f.remote), f.data)
                total += Int64(f.data.count)
                if let c = f.component {
                    var comp = components[c] ?? ComponentManifest(precision: spec.variant == .native ? .fp16 : .q8, files: [])
                    comp.files.append(FileEntry(path: f.logical, remote: f.remote, bytes: Int64(f.data.count), sha256: digest))
                    components[c] = comp
                } else {
                    aux[f.logical] = AuxiliaryFile(remote: f.remote, bytes: Int64(f.data.count), sha256: digest)
                }
            }
            let manifest = ModelManifest(
                modelId: modelId, displayName: displayName, variant: spec.variant, release: release, origin: .published,
                engine: Engine(family: "fake", formatVersion: 1, predicateVersion: 1),
                quantization: spec.variant == .native ? nil : Quantization(recipe: "r", bits: 6, groupSize: 64, componentPrecision: [:]),
                provenance: Provenance(sources: [ProvenanceSource(repo: "org/upstream", revision: Self.revision)], createdAt: "2026-12-01T00:00:00Z"),
                license: license, source: SourcePin(repo: Self.repo, revision: Self.revision), requires: Requires(storeClient: 1),
                components: components, files: aux, totalBytes: total)
            try manifest.validate()
            let bytes = try manifest.canonicalData
            let path = "\(modelId)/\(spec.variant.rawValue)/quantum-model.json"
            transport.register(Self.fileURL(path), bytes)
            refs[spec.variant.rawValue] = CatalogueVariant(
                manifest: ManifestReference(repo: Self.repo, revision: Self.revision, path: path,
                                            sha256: CanonicalJSON.sha256Hex(bytes), bytes: Int64(bytes.count)),
                totalBytes: spec.catalogueBytes ?? total)
        }
        let entry = CatalogueEntry(
            modelId: modelId, displayName: displayName, origin: .published,
            license: CatalogueLicense(id: license.id, name: license.name, acceptance: license.acceptance,
                                      restrictions: license.restrictions, label: license.label),
            release: release, category: category, kind: kind, variants: refs)
        entries.removeAll { $0.modelId == modelId }
        entries.append(entry)
        return entry
    }

    /// Registers the catalogue document where `CatalogueClient()` fetches it.
    @discardableResult
    public func publish() throws -> Catalogue {
        defer { sequence += 1 }
        let c = Catalogue(sequence: sequence, generatedAt: "2026-12-06T00:00:00Z", models: entries)
        let client = CatalogueClient()
        let url = try HuggingFaceURL.resolveDataset(repo: client.repo, revision: client.revision, path: client.path)
        transport.register(url.absoluteString, try c.canonicalData)
        return c
    }
}
