import CryptoKit
import Darwin
import Foundation
import Testing
import QuantumStore

// MARK: - Fake transport (test target only; no network, no URLSessionTransport)

struct FakeError: Error, Equatable { var message: String }

final class FakeTransport: BlobTransport, @unchecked Sendable {
    struct Call: Equatable { var url: String; var offset: Int64 }

    static let chunkSize = 256 * 1024

    private let lock = NSLock()
    private var resources: [String: Data] = [:]
    private var _calls: [Call] = []
    private var _honoursRange = true
    private var failAfter: [String: Int64] = [:]      // one-shot: throw after N body bytes of one call
    private var pauseAfter: [String: Int64] = [:]     // one-shot: after N body bytes, wait until cancelled
    private var corrupt: [String: Int] = [:]          // flip the byte at this absolute index, always

    func register(_ url: String, _ data: Data) { lock.lock(); resources[url] = data; lock.unlock() }
    func knows(_ url: String) -> Bool { lock.lock(); defer { lock.unlock() }; return resources[url] != nil }
    var calls: [Call] { lock.lock(); defer { lock.unlock() }; return _calls }
    func resetCalls() { lock.lock(); _calls = []; lock.unlock() }
    func calls(to url: String) -> [Call] { calls.filter { $0.url == url } }
    func setHonoursRange(_ v: Bool) { lock.lock(); _honoursRange = v; lock.unlock() }
    func failOnce(_ url: String, afterBytes n: Int64) { lock.lock(); failAfter[url] = n; lock.unlock() }
    func pauseOnce(_ url: String, afterBytes n: Int64) { lock.lock(); pauseAfter[url] = n; lock.unlock() }
    func corruptByte(_ url: String, at index: Int) { lock.lock(); corrupt[url] = index; lock.unlock() }

    private func record(_ key: String, _ offset: Int64) -> (Data?, Bool, Int64?, Int64?, Int?) {
        lock.lock(); defer { lock.unlock() }
        _calls.append(Call(url: key, offset: offset))
        return (resources[key], _honoursRange, failAfter.removeValue(forKey: key),
                pauseAfter.removeValue(forKey: key), corrupt[key])
    }

    func fetch(_ url: URL, from offset: Int64) async throws -> TransportResponse {
        let key = url.absoluteString
        let (data, honours, fail, pause, flip) = record(key, offset)
        guard var full = data else { throw FakeError(message: "unknown URL \(key)") }
        if let flip, flip < full.count { full[flip] ^= 0xFF }
        let start = honours ? Int(offset) : 0
        let body = full.subdata(in: start..<full.count)
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            let producer = Task {
                var served = 0
                while served < body.count {
                    if let fail, Int64(served) >= fail { continuation.finish(throwing: FakeError(message: "dropped")); return }
                    if let pause, Int64(served) >= pause {
                        // Waits for the consumer to cancel; the bound is only a safety net.
                        try? await Task.sleep(for: .seconds(600))
                        continuation.finish()
                        return
                    }
                    var end = min(served + Self.chunkSize, body.count)
                    if let fail { end = min(end, Int(fail)) }
                    if let pause { end = min(end, Int(pause)) }
                    continuation.yield(body.subdata(in: served..<end))
                    served = end
                }
                if let fail, Int64(served) >= fail { continuation.finish(throwing: FakeError(message: "dropped")); return }
                continuation.finish()
            }
            continuation.onTermination = { _ in producer.cancel() }
        }
        return TransportResponse(startOffset: Int64(start), totalLength: Int64(full.count), body: stream)
    }
}

/// Fails the test when asked for a URL the fake does not serve (i.e. any real URL).
struct GuardTransport: BlobTransport {
    let fake: FakeTransport
    func fetch(_ url: URL, from offset: Int64) async throws -> TransportResponse {
        guard fake.knows(url.absoluteString) else {
            Issue.record("transport asked for unregistered URL \(url.absoluteString)")
            throw FakeError(message: "unregistered URL")
        }
        return try await fake.fetch(url, from: offset)
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    private var prompts: [LicensePrompt] = []
    var count: Int { lock.lock(); defer { lock.unlock() }; return n }
    var seen: [LicensePrompt] { lock.lock(); defer { lock.unlock() }; return prompts }
    func hit(_ p: LicensePrompt) { lock.lock(); n += 1; prompts.append(p); lock.unlock() }
}

// MARK: - Model builder

let testRepo = "quantum-suite/Fake-Quantum-MLX"
let testRevision = String(repeating: "a", count: 40)

func fileURL(_ remote: String) -> String { "https://huggingface.co/\(testRepo)/resolve/\(testRevision)/\(remote)" }

func pattern(_ count: Int, seed: UInt8) -> Data {
    var d = Data(count: count)
    for i in 0..<count { d[i] = UInt8(truncatingIfNeeded: i &* 31 &+ Int(seed) &* 7 &+ (i >> 8)) }
    return d
}

struct FileSpec {
    var remote: String
    var logical: String
    var component: String?   // nil → manifest `files`
    var data: Data
}

struct VariantSpec {
    var variant: Variant
    var files: [FileSpec]
    var licenseId = "lic-1"
    var acceptance: Acceptance = .none
}

struct Built {
    var entry: CatalogueEntry
    var manifestBytes: [Variant: Data]
    func manifestURL(_ v: Variant) -> String { fileURL("\(v.rawValue)/quantum-model.json") }
}

func build(modelId: String = "fake-model", release: Int = 1, variants: [VariantSpec], into fake: FakeTransport) throws -> Built {
    var refs: [String: CatalogueVariant] = [:]
    var bytesByVariant: [Variant: Data] = [:]
    for spec in variants {
        var components: [String: ComponentManifest] = [:]
        var aux: [String: AuxiliaryFile] = [:]
        var total: Int64 = 0
        for f in spec.files {
            let digest = CanonicalJSON.sha256Hex(f.data)
            fake.register(fileURL(f.remote), f.data)
            total += Int64(f.data.count)
            if let c = f.component {
                var comp = components[c] ?? ComponentManifest(precision: .q8, files: [])
                comp.files.append(FileEntry(path: f.logical, remote: f.remote, bytes: Int64(f.data.count), sha256: digest))
                components[c] = comp
            } else {
                aux[f.logical] = AuxiliaryFile(remote: f.remote, bytes: Int64(f.data.count), sha256: digest)
            }
        }
        let manifest = ModelManifest(
            modelId: modelId, displayName: "Fake Model", variant: spec.variant, release: release, origin: .published,
            engine: Engine(family: "fake", formatVersion: 1, predicateVersion: 1),
            quantization: Quantization(recipe: "r", bits: 6, groupSize: 64, componentPrecision: [:]),
            provenance: Provenance(sources: [ProvenanceSource(repo: "org/upstream", revision: testRevision)], createdAt: "2026-12-01T00:00:00Z"),
            license: License(id: spec.licenseId, name: "Fake license", acceptance: spec.acceptance, contentFilter: .none),
            source: SourcePin(repo: testRepo, revision: testRevision), requires: Requires(storeClient: 1),
            components: components, files: aux, totalBytes: total)
        try manifest.validate()
        let bytes = try manifest.canonicalData
        bytesByVariant[spec.variant] = bytes
        let path = "\(spec.variant.rawValue)/quantum-model.json"
        fake.register(fileURL(path), bytes)
        refs[spec.variant.rawValue] = CatalogueVariant(
            manifest: ManifestReference(repo: testRepo, revision: testRevision, path: path,
                                        sha256: CanonicalJSON.sha256Hex(bytes), bytes: Int64(bytes.count)))
    }
    let first = variants[0]
    let entry = CatalogueEntry(
        modelId: modelId, displayName: "Fake Model", origin: .published,
        license: CatalogueLicense(id: first.licenseId, acceptance: first.acceptance), release: release, variants: refs)
    return Built(entry: entry, manifestBytes: bytesByVariant)
}

func threeComponentSpec(_ variant: Variant = .q6) -> VariantSpec {
    VariantSpec(variant: variant, files: [
        FileSpec(remote: "\(variant.rawValue)/transformer/w.bin", logical: "transformer/w.bin", component: "transformer",
                 data: pattern(300_000, seed: 1)),
        FileSpec(remote: "\(variant.rawValue)/vae/v.bin", logical: "vae/v.bin", component: "vae", data: pattern(100_000, seed: 2)),
        FileSpec(remote: "\(variant.rawValue)/text/t.bin", logical: "text/t.bin", component: "text_encoder", data: pattern(5, seed: 3)),
        FileSpec(remote: "LICENSE", logical: "LICENSE", component: nil, data: Data("license text".utf8)),
    ])
}

func makeStore() throws -> (ModelStore, StoreLayout) {
    let layout = StoreLayout(root: try freshDirectory())
    return (ModelStore(layout: layout), layout)
}

func partFiles(_ layout: StoreLayout) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: layout.tmpDir.path)) ?? []).filter { $0.hasSuffix(".part") }
}

func blobData(_ layout: StoreLayout, _ sha: String) throws -> Data {
    try Data(contentsOf: BlobStore(layout: layout).url(for: sha))
}

let yes: @Sendable (LicensePrompt) async -> Bool = { _ in true }

// MARK: - Tests

@Suite struct InstallTests {
    @Test func freshInstallOfThreeComponents() async throws {
        let (store, layout) = try makeStore()
        let fake = FakeTransport()
        let spec = threeComponentSpec()
        let built = try build(variants: [spec], into: fake)
        let model = try await store.install(entry: built.entry, variant: .q6, app: "app.a", minRelease: 1,
                                            transport: GuardTransport(fake: fake), acceptLicense: yes)
        for f in spec.files {
            let sha = CanonicalJSON.sha256Hex(f.data)
            let url = try BlobStore(layout: layout).url(for: sha)
            #expect(try blobData(layout, sha) == f.data)
            let perms = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
            #expect(perms == 0o444)
            #expect(fake.calls(to: fileURL(f.remote)) == [.init(url: fileURL(f.remote), offset: 0)])
        }
        #expect(fake.calls.count == spec.files.count + 1)
        let manifestFile = layout.manifestURL(modelId: "fake-model", variant: .q6, release: 1)
        #expect(try Data(contentsOf: manifestFile) == built.manifestBytes[.q6])
        let installs = try await store.installs()
        #expect(installs.installed == [model])
        #expect(model.manifestSha256 == CanonicalJSON.sha256Hex(built.manifestBytes[.q6]!))
        #expect(model.licenseId == "lic-1")
        #expect(installs.requirements == [InstallRequirement(app: "app.a", modelId: "fake-model", variant: .q6, minRelease: 1)])
        #expect(partFiles(layout).isEmpty)
    }

    private func bigSpec() -> (VariantSpec, FileSpec) {
        let big = FileSpec(remote: "q6/transformer/big.bin", logical: "transformer/big.bin", component: "transformer",
                           data: pattern(3 * 1_048_576, seed: 9))
        let small = FileSpec(remote: "q6/vae/v.bin", logical: "vae/v.bin", component: "vae", data: pattern(70_000, seed: 4))
        let lic = FileSpec(remote: "LICENSE", logical: "LICENSE", component: nil, data: Data("l".utf8))
        return (VariantSpec(variant: .q6, files: [big, small, lic]), big)
    }

    @Test func resumeAfterInterruption() async throws {
        let (store, layout) = try makeStore()
        let fake = FakeTransport()
        let (spec, big) = bigSpec()
        let built = try build(variants: [spec], into: fake)
        let bigURL = fileURL(big.remote)
        let sha = CanonicalJSON.sha256Hex(big.data)
        fake.failOnce(bigURL, afterBytes: 1_048_576)
        await #expect(throws: FakeError(message: "dropped")) {
            _ = try await store.install(entry: built.entry, variant: .q6, app: "a", minRelease: 1,
                                        transport: GuardTransport(fake: fake), acceptLicense: yes)
        }
        let part = layout.tmpDir.appendingPathComponent(sha + ".part")
        #expect(try Data(contentsOf: part) == big.data.prefix(1_048_576))
        #expect(!BlobStore(layout: layout).contains(sha))
        #expect(try await store.installs().installed.isEmpty)

        fake.resetCalls()
        _ = try await store.install(entry: built.entry, variant: .q6, app: "a", minRelease: 1,
                                    transport: GuardTransport(fake: fake), acceptLicense: yes)
        #expect(fake.calls(to: bigURL) == [.init(url: bigURL, offset: 1_048_576)])
        #expect(try blobData(layout, sha) == big.data)
        #expect(partFiles(layout).isEmpty)
        #expect(try await store.installs().installed.count == 1)
    }

    @Test func serverIgnoringRangeRestartsFromZero() async throws {
        let (store, layout) = try makeStore()
        let fake = FakeTransport()
        let (spec, big) = bigSpec()
        let built = try build(variants: [spec], into: fake)
        let bigURL = fileURL(big.remote)
        fake.failOnce(bigURL, afterBytes: 1_048_576)
        await #expect(throws: FakeError(message: "dropped")) {
            _ = try await store.install(entry: built.entry, variant: .q6, app: "a", minRelease: 1,
                                        transport: GuardTransport(fake: fake), acceptLicense: yes)
        }
        fake.resetCalls()
        fake.setHonoursRange(false)
        _ = try await store.install(entry: built.entry, variant: .q6, app: "a", minRelease: 1,
                                    transport: GuardTransport(fake: fake), acceptLicense: yes)
        #expect(fake.calls(to: bigURL) == [.init(url: bigURL, offset: 1_048_576)])
        #expect(try blobData(layout, CanonicalJSON.sha256Hex(big.data)) == big.data)
        #expect(partFiles(layout).isEmpty)
    }

    @Test func corruptedByteFailsWithoutManifestOrBlob() async throws {
        let (store, layout) = try makeStore()
        let fake = FakeTransport()
        let spec = threeComponentSpec()
        let built = try build(variants: [spec], into: fake)
        let victim = spec.files[1]
        fake.corruptByte(fileURL(victim.remote), at: 1234)
        var caught: StoreError?
        do {
            _ = try await store.install(entry: built.entry, variant: .q6, app: "a", minRelease: 1,
                                        transport: GuardTransport(fake: fake), acceptLicense: yes)
        } catch let e as StoreError { caught = e }
        guard case .integrity = caught else { Issue.record("expected integrity, got \(String(describing: caught))"); return }
        #expect(!FileManager.default.fileExists(atPath: layout.manifestURL(modelId: "fake-model", variant: .q6, release: 1).path))
        #expect(!BlobStore(layout: layout).contains(CanonicalJSON.sha256Hex(victim.data)))
        #expect(partFiles(layout).isEmpty)
        let installs = try await store.installs()
        #expect(installs.installed.isEmpty && installs.requirements.isEmpty)
    }

    @Test func variantsShareCommonFiles() async throws {
        let (store, layout) = try makeStore()
        let fake = FakeTransport()
        func spec(_ v: Variant) -> VariantSpec {
            VariantSpec(variant: v, files: [
                FileSpec(remote: "common/vae/v.bin", logical: "vae/v.bin", component: "vae", data: pattern(80_000, seed: 5)),
                FileSpec(remote: "common/text/t.bin", logical: "text/t.bin", component: "text_encoder", data: pattern(90_000, seed: 6)),
                FileSpec(remote: "\(v.rawValue)/transformer/a.bin", logical: "transformer/a.bin", component: "transformer",
                         data: pattern(70_000, seed: v == .q8 ? 7 : 8)),
                FileSpec(remote: "\(v.rawValue)/transformer/b.bin", logical: "transformer/b.bin", component: "transformer",
                         data: pattern(60_000, seed: v == .q8 ? 17 : 18)),
            ])
        }
        let built = try build(variants: [spec(.q8), spec(.q6)], into: fake)
        let transport = GuardTransport(fake: fake)
        _ = try await store.install(entry: built.entry, variant: .q8, app: "a", minRelease: 1, transport: transport, acceptLicense: yes)
        fake.resetCalls()
        _ = try await store.install(entry: built.entry, variant: .q6, app: "a", minRelease: 1, transport: transport, acceptLicense: yes)
        let urls = Set(fake.calls.map(\.url))
        #expect(urls == [built.manifestURL(.q6), fileURL("q6/transformer/a.bin"), fileURL("q6/transformer/b.bin")])
        #expect(fake.calls.count == 3)
        let installs = try await store.installs()
        #expect(Set(installs.installed.map(\.variant)) == [.q8, .q6])
        for v in [Variant.q8, .q6] {
            #expect(try Data(contentsOf: layout.manifestURL(modelId: "fake-model", variant: v, release: 1)) == built.manifestBytes[v])
        }
    }

    @Test func licenseClickThrough() async throws {
        func spec(_ v: Variant, license: String) -> VariantSpec {
            var s = threeComponentSpec(v)
            s.licenseId = license; s.acceptance = .clickThrough
            return s
        }
        // Declined: only the manifest is fetched, nothing is recorded.
        do {
            let (store, layout) = try makeStore()
            let fake = FakeTransport()
            let built = try build(variants: [spec(.q8, license: "lic-1")], into: fake)
            let counter = Counter()
            await #expect(throws: StoreError.licenseDeclined) {
                _ = try await store.install(entry: built.entry, variant: .q8, app: "a", minRelease: 1,
                                            transport: GuardTransport(fake: fake), acceptLicense: { p in counter.hit(p); return false })
            }
            #expect(counter.count == 1)
            #expect(fake.calls.map(\.url) == [built.manifestURL(.q8)])
            let installs = try await store.installs()
            #expect(installs.installed.isEmpty && installs.requirements.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: layout.manifestURL(modelId: "fake-model", variant: .q8, release: 1).path))
        }
        // Accepted once; the sibling variant does not ask again; a different license id asks again.
        let (store, _) = try makeStore()
        let fake = FakeTransport()
        let built = try build(variants: [spec(.q8, license: "lic-1"), spec(.q6, license: "lic-1")], into: fake)
        let other = try build(variants: [spec(.q4, license: "lic-2")], into: fake)
        let transport = GuardTransport(fake: fake)
        let counter = Counter()
        let accept: @Sendable (LicensePrompt) async -> Bool = { p in counter.hit(p); return true }
        let first = try await store.install(entry: built.entry, variant: .q8, app: "a", minRelease: 1, transport: transport, acceptLicense: accept)
        #expect(counter.count == 1)
        #expect(counter.seen[0].license.id == "lic-1" && counter.seen[0].modelId == "fake-model")
        #expect(first.licenseId == "lic-1")
        #expect(first.licenseAcceptedAt != nil)
        let second = try await store.install(entry: built.entry, variant: .q6, app: "a", minRelease: 1, transport: transport, acceptLicense: accept)
        #expect(counter.count == 1)
        #expect(second.licenseId == "lic-1" && second.licenseAcceptedAt == first.licenseAcceptedAt)
        let third = try await store.install(entry: other.entry, variant: .q4, app: "a", minRelease: 1, transport: transport, acceptLicense: accept)
        #expect(counter.count == 2)
        #expect(counter.seen[1].license.id == "lic-2")
        #expect(third.licenseId == "lic-2" && third.licenseAcceptedAt != nil)
    }

    @Test func badManifestsAreRefusedBeforeAnyBlobFetch() async throws {
        let manifestOnly: ([FakeTransport.Call], Built) -> Bool = { calls, built in
            calls.map(\.url) == [built.manifestURL(.q6)]
        }
        // (a) sha256 in the catalogue does not match the bytes.
        do {
            let (store, layout) = try makeStore()
            let fake = FakeTransport()
            var built = try build(variants: [threeComponentSpec()], into: fake)
            built.entry.variants["q6"]!.manifest!.sha256 = String(repeating: "0", count: 64)
            var caught: StoreError?
            do {
                _ = try await store.install(entry: built.entry, variant: .q6, app: "a", minRelease: 1,
                                            transport: GuardTransport(fake: fake), acceptLicense: yes)
            } catch let e as StoreError { caught = e }
            guard case .integrity = caught else { Issue.record("expected integrity, got \(String(describing: caught))"); return }
            #expect(manifestOnly(fake.calls, built))
            #expect(try await store.installs().installed.isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: layout.manifestsDir.path).isEmpty)
        }
        // (b) valid JSON, matching sha, but not canonical (one extra space).
        do {
            let (store, _) = try makeStore()
            let fake = FakeTransport()
            var built = try build(variants: [threeComponentSpec()], into: fake)
            var spaced = built.manifestBytes[.q6]!
            spaced.insert(0x20, at: 1)  // "{ \"..."
            fake.register(built.manifestURL(.q6), spaced)
            built.entry.variants["q6"]!.manifest!.sha256 = CanonicalJSON.sha256Hex(spaced)
            built.entry.variants["q6"]!.manifest!.bytes = Int64(spaced.count)
            await #expect(throws: StoreError.notCanonical) {
                _ = try await store.install(entry: built.entry, variant: .q6, app: "a", minRelease: 1,
                                            transport: GuardTransport(fake: fake), acceptLicense: yes)
            }
            #expect(manifestOnly(fake.calls, built))
            #expect(try await store.installs().installed.isEmpty)
        }
        // (c) manifest release differs from the catalogue release.
        do {
            let (store, _) = try makeStore()
            let fake = FakeTransport()
            var built = try build(variants: [threeComponentSpec()], into: fake)
            built.entry.release = 2
            var caught: StoreError?
            do {
                _ = try await store.install(entry: built.entry, variant: .q6, app: "a", minRelease: 1,
                                            transport: GuardTransport(fake: fake), acceptLicense: yes)
            } catch let e as StoreError { caught = e }
            guard case .manifestMismatch = caught else { Issue.record("expected manifestMismatch, got \(String(describing: caught))"); return }
            #expect(manifestOnly(fake.calls, built))
            #expect(try await store.installs().installed.isEmpty)
        }
    }

    @Test func alreadyInstalledFromSecondApp() async throws {
        let (store, _) = try makeStore()
        let fake = FakeTransport()
        var spec = threeComponentSpec()
        spec.acceptance = .clickThrough
        let built = try build(variants: [spec], into: fake)
        let transport = GuardTransport(fake: fake)
        let first = try await store.install(entry: built.entry, variant: .q6, app: "app.a", minRelease: 1, transport: transport, acceptLicense: yes)
        let callsBefore = fake.calls.count
        let counter = Counter()
        let second = try await store.install(entry: built.entry, variant: .q6, app: "app.b", minRelease: 2, transport: transport,
                                             acceptLicense: { p in counter.hit(p); return false })
        #expect(counter.count == 0)
        #expect(second == first)
        // Only the manifest is re-fetched (needed to learn the identity); no blob is requested.
        let newCalls = Array(fake.calls.dropFirst(callsBefore))
        #expect(newCalls.map(\.url) == [built.manifestURL(.q6)])
        let installs = try await store.installs()
        #expect(installs.installed.count == 1)
        #expect(installs.requirements == [
            InstallRequirement(app: "app.a", modelId: "fake-model", variant: .q6, minRelease: 1),
            InstallRequirement(app: "app.b", modelId: "fake-model", variant: .q6, minRelease: 2),
        ])
    }

    @Test func concurrentInstallsFromTwoStoreInstances() async throws {
        let root = try freshDirectory()
        let layout = StoreLayout(root: root)
        let storeA = ModelStore(layout: layout), storeB = ModelStore(layout: layout)
        let fake = FakeTransport()
        let (spec, big) = bigSpec()
        let built = try build(variants: [spec], into: fake)
        let transport = GuardTransport(fake: fake)
        async let a = storeA.install(entry: built.entry, variant: .q6, app: "app.a", minRelease: 1, transport: transport, acceptLicense: yes)
        async let b = storeB.install(entry: built.entry, variant: .q6, app: "app.b", minRelease: 1, transport: transport, acceptLicense: yes)
        let (ra, rb) = try await (a, b)
        #expect(ra.manifestSha256 == rb.manifestSha256)
        for f in spec.files { #expect(try blobData(layout, CanonicalJSON.sha256Hex(f.data)) == f.data) }
        #expect(try blobData(layout, CanonicalJSON.sha256Hex(big.data)) == big.data)
        let installs = try await ModelStore(layout: layout).installs()
        #expect(installs.installed.count == 1)
        #expect(Set(installs.requirements.map(\.app)) == ["app.a", "app.b"] && installs.requirements.count == 2)
        #expect(try Data(contentsOf: layout.manifestURL(modelId: "fake-model", variant: .q6, release: 1)) == built.manifestBytes[.q6])
        #expect(partFiles(layout).isEmpty)
    }

    @Test func cancellationKeepsPartAndLaterInstallResumes() async throws {
        let (store, layout) = try makeStore()
        let fake = FakeTransport()
        let (spec, big) = bigSpec()
        let built = try build(variants: [spec], into: fake)
        let bigURL = fileURL(big.remote)
        let sha = CanonicalJSON.sha256Hex(big.data)
        fake.pauseOnce(bigURL, afterBytes: 1_048_576)
        let (signal, signalContinuation) = AsyncStream<Void>.makeStream()
        let transport = GuardTransport(fake: fake)
        let task = Task {
            try await store.install(entry: built.entry, variant: .q6, app: "a", minRelease: 1, transport: transport, acceptLicense: yes,
                                    progress: { p in
                if p.path == "transformer/big.bin" && p.bytesDone >= 1_048_576 { signalContinuation.yield() }
            })
        }
        for await _ in signal { break }
        task.cancel()
        let result = await task.result
        guard case .failure(let error) = result, error is CancellationError else {
            Issue.record("expected CancellationError, got \(result)"); return
        }
        let part = layout.tmpDir.appendingPathComponent(sha + ".part")
        #expect(try Data(contentsOf: part) == big.data.prefix(1_048_576))
        #expect(try await store.installs().installed.isEmpty)

        fake.resetCalls()
        _ = try await store.install(entry: built.entry, variant: .q6, app: "a", minRelease: 1, transport: transport, acceptLicense: yes)
        #expect(fake.calls(to: bigURL) == [.init(url: bigURL, offset: 1_048_576)])
        #expect(try blobData(layout, sha) == big.data)
        #expect(partFiles(layout).isEmpty)
    }

    // MARK: - Extra witnesses for decisions in the brief

    @Test func localConversionIsNotInstallable() async throws {
        let (store, _) = try makeStore()
        let fake = FakeTransport()
        var built = try build(variants: [threeComponentSpec()], into: fake)
        built.entry.origin = .localConversion
        await #expect(throws: StoreError.notInstallable(.localConversion)) {
            _ = try await store.install(entry: built.entry, variant: .q6, app: "a", minRelease: 1,
                                        transport: GuardTransport(fake: fake), acceptLicense: yes)
        }
        #expect(fake.calls.isEmpty)
    }

    @Test func urlBuilderEncodesSegments() throws {
        let url = try HuggingFaceURL.resolve(repo: "org/na me", revision: "abc", path: "q6/a b/ü#?.bin")
        #expect(url.absoluteString == "https://huggingface.co/org/na%20me/resolve/abc/q6/a%20b/%C3%BC%23%3F.bin")
    }

    @Test func partLongerThanExpectedIsTruncated() async throws {
        let (store, layout) = try makeStore()
        let fake = FakeTransport()
        let spec = threeComponentSpec()
        let built = try build(variants: [spec], into: fake)
        let f = spec.files[0]
        let sha = CanonicalJSON.sha256Hex(f.data)
        try await store.open()
        try FileManager.default.createDirectory(at: layout.tmpDir, withIntermediateDirectories: true)
        try (f.data + Data(count: 500)).write(to: layout.tmpDir.appendingPathComponent(sha + ".part"))
        _ = try await store.install(entry: built.entry, variant: .q6, app: "a", minRelease: 1,
                                    transport: GuardTransport(fake: fake), acceptLicense: yes)
        #expect(fake.calls(to: fileURL(f.remote)) == [.init(url: fileURL(f.remote), offset: 0)])
        #expect(try blobData(layout, sha) == f.data)
    }
}
