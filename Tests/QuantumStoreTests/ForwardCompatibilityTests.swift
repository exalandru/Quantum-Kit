import CryptoKit
import Darwin
import Foundation
import Testing
@testable import QuantumStore

// Forward compatibility of the model store formats (lot K, K-I1..K-I6). Every fixture of a "newer writer" is JSON written
// by hand in this file, never produced by this package's encoder: an encoder that shares the reader's types cannot
// reveal what the reader does with a field it has never heard of.

// MARK: - Helpers

private func canon(_ json: String) throws -> Data { CanonicalJSON.encode(try JSONValue(jsonData: Data(json.utf8))) }

private func catalogueURL() throws -> String {
    let c = CatalogueClient()
    return try HuggingFaceURL.resolveDataset(repo: c.repo, revision: c.revision, path: c.path).absoluteString
}

private func tree(_ url: URL) throws -> JSONValue { try JSONValue(jsonData: Data(contentsOf: url)) }

private func sha(_ data: Data) -> String { CanonicalJSON.sha256Hex(data) }

private func writeBlob(_ layout: StoreLayout, _ data: Data) throws -> String {
    let digest = sha(data)
    let url = try BlobStore(layout: layout).url(for: digest)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url)
    return digest
}

private func array(_ v: JSONValue?) -> [JSONValue] {
    if case .array(let a)? = v { return a }
    return []
}

private func blobExists(_ layout: StoreLayout, _ digest: String) -> Bool {
    (try? BlobStore(layout: layout).url(for: digest)).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
}

private let newerCatalogue = """
{
  "schema": "quantum-catalog/1.1",
  "sequence": 7,
  "generatedAt": "2027-02-01T00:00:00Z",
  "futureTopLevel": {"hello": [1, 2, 3]},
  "models": [
    {"modelId": "keep-plain", "displayName": "Keep plain", "origin": "published",
     "license": {"id": "apache", "acceptance": "none"}, "release": 1, "variants": {"q8": {"totalBytes": 100}}},
    {"modelId": "keep-with-q5", "displayName": "Keep with q5", "origin": "published", "futureEntryField": true,
     "license": {"id": "apache", "acceptance": "click-through", "futureLicenseField": "x"}, "release": 2,
     "variants": {"q8": {"totalBytes": 100}, "q5": {"totalBytes": 70}}},
    {"modelId": "only-q5", "displayName": "Only q5", "origin": "published",
     "license": {"id": "apache", "acceptance": "none"}, "release": 1, "variants": {"q5": {"totalBytes": 70}}},
    {"modelId": "odd-origin", "displayName": "Odd origin", "origin": "mirrored",
     "license": {"id": "apache", "acceptance": "none"}, "release": 1, "variants": {"q8": {"totalBytes": 100}}},
    {"modelId": "gated-v2", "displayName": "Gated v2", "origin": "published",
     "license": {"id": "apache", "acceptance": "gated-v2"}, "release": 1, "variants": {"q8": {"totalBytes": 100}}},
    {"modelId": "no-name", "origin": "published",
     "license": {"id": "apache", "acceptance": "none"}, "release": 1, "variants": {"q8": {"totalBytes": 100}}},
    {"modelId": "bad-type", "displayName": "Bad type", "origin": "published",
     "license": {"id": "apache", "acceptance": "none"}, "release": "three", "variants": {"q8": {"totalBytes": 100}}}
  ]
}
"""

// MARK: - K-I1..K-I3: catalogue

@Suite struct CatalogueForwardCompatibilityTests {
    @Test func catalogueKeepsKnownEntriesAndCountsTheSkippedOnes() async throws {
        let (store, _) = try makeStore()
        let fake = FakeTransport()
        fake.register(try catalogueURL(), try canon(newerCatalogue))
        let catalogue = try await CatalogueClient().refresh(store: store, transport: fake)
        #expect(catalogue.models.map(\.modelId) == ["keep-plain", "keep-with-q5"])
        #expect(catalogue.skippedEntryCount == 5)
        // The unknown variant is left out of its entry; the known one stays; the click-through licence stays click-through.
        #expect(catalogue.models[1].variants.keys.sorted() == ["q8"])
        #expect(catalogue.models[1].license.acceptance == .clickThrough)
        // The cached copy reads the same way (what the next launch sees).
        let cached = try #require(try await CatalogueClient().cached(store: store))
        #expect(cached.models.map(\.modelId) == ["keep-plain", "keep-with-q5"] && cached.skippedEntryCount == 5)
        #expect(catalogue.schema == "quantum-catalog/1.1")
    }

    @Test func aHigherCatalogueMajorIsUpdateRequiredNotCorruptNorOffline() async throws {
        let (store, layout) = try makeStore()
        let fake = FakeTransport()
        fake.register(try catalogueURL(), try canon(newerCatalogue))
        _ = try await CatalogueClient().refresh(store: store, transport: fake)
        let before = try Data(contentsOf: layout.storeJSON)
        fake.register(try catalogueURL(), try canon(
            #"{"schema":"quantum-catalog/2","sequence":9,"generatedAt":"2027-03-01T00:00:00Z","entries":{"anything":[1]}}"#))
        await #expect(throws: StoreError.updateRequired(.schema("quantum-catalog/2"))) {
            _ = try await CatalogueClient().refresh(store: store, transport: fake)
        }
        // Nothing was accepted: the cache and the anti-rollback state are untouched.
        #expect(try Data(contentsOf: layout.storeJSON) == before)
        let cached = try #require(try await CatalogueClient().cached(store: store))
        #expect(cached.sequence == 7)
    }

    @Test func schemaStringGrammar() {
        let c = SchemaVersion.compare
        #expect(c("quantum-catalog/1", "quantum-catalog/1") == .compatible)
        #expect(c("quantum-catalog/1.0", "quantum-catalog/1") == .compatible)
        #expect(c("quantum-catalog/1.27", "quantum-catalog/1") == .compatible)
        #expect(c("quantum-catalog/2", "quantum-catalog/1") == .updateRequired)
        #expect(c("quantum-catalog/10.1", "quantum-catalog/1") == .updateRequired)
        #expect(c("quantum-catalog/0", "quantum-catalog/1") == .unsupported)
        #expect(c("quantum-model/1", "quantum-catalog/1") == .unsupported)
        for bad in ["quantum-catalog", "quantum-catalog/", "quantum-catalog/1.", "quantum-catalog/.1", "quantum-catalog/1.2.3",
                    "quantum-catalog/v1", "quantum-catalog/-1", "/1"] {
            #expect(c(bad, "quantum-catalog/1") == .unsupported, "\(bad)")
        }
        #expect(SchemaVersion("quantum-catalog/1.4") == SchemaVersion("quantum-catalog/1.4"))
        #expect(SchemaVersion("quantum-catalog/1.4")?.minor == 4 && SchemaVersion("quantum-catalog/3")?.minor == nil)
    }

    @Test func installsDecodingSkipsEntriesItCannotUnderstand() throws {
        let json = """
        {"schema":"quantum-installs/1.2","futureTop":1,
         "requirements":[{"app":"a","modelId":"m","variant":"q8","minRelease":1,"extra":true},
                         {"app":"a","modelId":"m","variant":"q5","minRelease":1}],
         "installed":[{"modelId":"m","variant":"q8","release":1,"manifestSha256":"x","origin":"published","installedAt":"t"},
                      {"modelId":"m","variant":"q8","release":2,"manifestSha256":"y","origin":"mirrored","installedAt":"t"}]}
        """
        let installs = try Installs.decode(from: Data(json.utf8))
        #expect(installs.requirements.map(\.variant) == [.q8])
        #expect(installs.installed.map(\.release) == [1])
    }
}

// MARK: - K-I3 / K-I4: manifests, store client, minClient

@Suite struct StoreClientGateTests {
    /// The built manifest of `.q6`, hand-edited by `edit`, served in place of the original, with a catalogue entry that points at it.
    private func edited(_ built: Built, into fake: FakeTransport, _ edit: (inout [String: JSONValue]) -> Void) throws -> CatalogueEntry {
        guard case .object(var o) = try JSONValue(jsonData: built.manifestBytes[.q6]!) else { throw FakeError(message: "not an object") }
        edit(&o)
        let bytes = CanonicalJSON.encode(.object(o))
        fake.register(built.manifestURL(.q6), bytes)
        var entry = built.entry
        let old = try #require(entry.variants["q6"]?.manifest)
        entry.variants["q6"] = CatalogueVariant(manifest: ManifestReference(
            repo: old.repo, revision: old.revision, path: old.path, sha256: sha(bytes), bytes: Int64(bytes.count)))
        return entry
    }

    private func setStoreClient(_ n: Int, _ o: inout [String: JSONValue]) {
        guard case .object(var r)? = o["requires"] else { return }
        r["storeClient"] = .int(Int64(n))
        o["requires"] = .object(r)
    }

    @Test func aManifestRequiringANewerStoreClientIsNotInstallable() async throws {
        let (store, layout) = try makeStore()
        let fake = FakeTransport()
        let built = try build(variants: [threeComponentSpec(.q6)], into: fake)
        let entry = try edited(built, into: fake) { setStoreClient(StoreClient.version + 1, &$0) }
        await #expect(throws: StoreError.updateRequired(.storeClient(StoreClient.version + 1))) {
            _ = try await store.install(entry: entry, variant: .q6, app: "app.a", minRelease: 1,
                                        transport: GuardTransport(fake: fake), acceptLicense: yes)
        }
        #expect(fake.calls.allSatisfy { $0.url == built.manifestURL(.q6) }, "no blob may be fetched")
        #expect(try await store.installs().installed.isEmpty && partFiles(layout).isEmpty)
    }

    @Test func aNewerMinorOfTheManifestSchemaStillInstalls() async throws {
        let (store, layout) = try makeStore()
        let fake = FakeTransport()
        let built = try build(variants: [threeComponentSpec(.q6)], into: fake)
        let entry = try edited(built, into: fake) { $0["schema"] = .string("quantum-model/1.3"); $0["futureField"] = .int(1) }
        let model = try await store.install(entry: entry, variant: .q6, app: "app.a", minRelease: 1,
                                            transport: GuardTransport(fake: fake), acceptLicense: yes)
        #expect(try await store.installs().installed == [model])
        let resolved = try await store.resolve(modelId: "fake-model", variant: .q6, app: "app.a")
        #expect(resolved.manifest.schema == "quantum-model/1.3")
        try await store.release(resolved)
        _ = layout
    }

    @Test func resolveRefusesThatModelOnlyWhenItsManifestNeedsANewerClient() async throws {
        let (store, layout) = try makeStore()
        let fake = FakeTransport()
        // `build` serves every model's manifest at one URL per variant: install one model before building the next.
        let first = try build(modelId: "first-model", variants: [threeComponentSpec(.q6)], into: fake)
        _ = try await store.install(entry: first.entry, variant: .q6, app: "app.a", minRelease: 1,
                                    transport: GuardTransport(fake: fake), acceptLicense: yes)
        let second = try build(modelId: "second-model", variants: [threeComponentSpec(.q6)], into: fake)
        _ = try await store.install(entry: second.entry, variant: .q6, app: "app.a", minRelease: 1,
                                    transport: GuardTransport(fake: fake), acceptLicense: yes)
        // A newer client replaced the manifest of the first model (hand edit) and recorded the new digest.
        guard case .object(var o) = try JSONValue(jsonData: first.manifestBytes[.q6]!) else { return }
        setStoreClient(StoreClient.version + 1, &o)
        let bytes = CanonicalJSON.encode(.object(o))
        try bytes.write(to: layout.manifestURL(modelId: "first-model", variant: .q6, release: 1))
        try await store.mutateInstalls { $0.installed[$0.installed.firstIndex { $0.modelId == "first-model" }!].manifestSha256 = sha(bytes) }
        await #expect(throws: StoreError.updateRequired(.storeClient(StoreClient.version + 1))) {
            _ = try await store.resolve(modelId: "first-model", variant: .q6, app: "app.a")
        }
        let ok = try await store.resolve(modelId: "second-model", variant: .q6, app: "app.a")
        try await store.release(ok)
    }

    @Test func minClientAboveTheConstantRefusesEveryOperationBeforeAnythingIsTouched() async throws {
        let root = try freshDirectory()
        let layout = StoreLayout(root: root)
        let storeJSON = #"{"schema":"quantum-store/1","createdAt":"2027-01-01T00:00:00Z","minClient":\#(StoreClient.version + 1)}"#
        try Data(storeJSON.utf8).write(to: layout.storeJSON)
        let store = ModelStore(layout: layout)
        let fake = FakeTransport()
        let built = try build(variants: [threeComponentSpec(.q6)], into: fake)
        let refused = StoreError.updateRequired(.minClient(StoreClient.version + 1))
        await #expect(throws: refused) { try await store.open() }
        await #expect(throws: refused) { _ = try await store.installs() }
        await #expect(throws: refused) { try await store.mutateInstalls { _ in } }
        await #expect(throws: refused) { _ = try await store.collectGarbage() }
        await #expect(throws: refused) {
            _ = try await store.install(entry: built.entry, variant: .q6, app: "app.a", minRelease: 1,
                                        transport: GuardTransport(fake: fake), acceptLicense: yes)
        }
        await #expect(throws: refused) { _ = try await store.resolve(modelId: "fake-model", variant: .q6, app: "app.a") }
        // Nothing was read or written: no directory, no installs.json, store.json byte for byte.
        let fm = FileManager.default
        for dir in [layout.manifestsDir, layout.leasesDir, layout.downloadsDir, layout.blobsDir] { #expect(!fm.fileExists(atPath: dir.path)) }
        #expect(!fm.fileExists(atPath: layout.installsJSON.path))
        #expect(try Data(contentsOf: layout.storeJSON) == Data(storeJSON.utf8))
        // The store opens for a client that satisfies minClient.
        try Data(storeJSON.replacingOccurrences(of: "\(StoreClient.version + 1)", with: "\(StoreClient.version)").utf8).write(to: layout.storeJSON)
        try await ModelStore(layout: layout).open()
    }

    @Test func aHigherStoreSchemaMajorIsUpdateRequiredToo() async throws {
        let layout = StoreLayout(root: try freshDirectory())
        try Data(#"{"schema":"quantum-store/2","createdAt":"2027-01-01T00:00:00Z"}"#.utf8).write(to: layout.storeJSON)
        await #expect(throws: StoreError.updateRequired(.schema("quantum-store/2"))) { try await ModelStore(layout: layout).open() }
    }
}

// MARK: - K-I5 / K-I6: rewrite-preserving files, GC on raw digests

@Suite struct RewritePreservingTests {
    private struct NewerWriterStore {
        var store: ModelStore
        var layout: StoreLayout
        var manifestSha: String
        var foreignBlobs: [String]
        var foreignManifest: URL
        var foreignEntry: JSONValue
        var foreignRequirement: JSONValue
    }

    /// A store with one real install (`fake-model` q6, requirement `app.a`) whose `installs.json` is then replaced by what a
    /// newer writer would have written: an unknown top-level field, unknown fields on known entries, an entry with a variant
    /// this client does not know (its manifest and blobs on disk) and a requirement for it.
    private func newerWriterStore() async throws -> NewerWriterStore {
        let (store, layout) = try makeStore()
        let fake = FakeTransport()
        let built = try build(variants: [threeComponentSpec(.q6)], into: fake)
        _ = try await store.install(entry: built.entry, variant: .q6, app: "app.a", minRelease: 1,
                                    transport: GuardTransport(fake: fake), acceptLicense: yes)
        let manifestSha = sha(built.manifestBytes[.q6]!)
        let x = try writeBlob(layout, Data("foreign blob x".utf8))
        let y = try writeBlob(layout, Data("foreign blob y".utf8))
        let foreignManifestBytes = Data("""
        {"schema":"quantum-model/2","modelId":"other-model","variant":"q5","release":1,"newShape":1,
         "components":{"transformer":{"files":[{"path":"w","sha256":"\(x)","bytes":14}],"precision":"q5"}},
         "files":{"LICENSE":{"sha256":"\(y)","bytes":14}}}
        """.utf8)
        let foreignManifest = layout.manifestsDir.appendingPathComponent("other-model", isDirectory: true)
            .appendingPathComponent("q5", isDirectory: true).appendingPathComponent("1.json")
        try FileManager.default.createDirectory(at: foreignManifest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try foreignManifestBytes.write(to: foreignManifest)
        let installsJSON = """
        {"schema":"quantum-installs/1.1","futureTopLevel":{"k":[1,2]},
         "requirements":[
           {"app":"app.a","modelId":"fake-model","variant":"q6","minRelease":1,"pinned":true},
           {"app":"app.z","modelId":"other-model","variant":"q5","minRelease":1,"futureFlag":true}],
         "installed":[
           {"modelId":"fake-model","variant":"q6","release":1,"manifestSha256":"\(manifestSha)","origin":"published",
            "licenseId":"lic-1","installedAt":"2026-12-01T00:00:00Z","channel":"beta"},
           {"modelId":"other-model","variant":"q5","release":1,"manifestSha256":"\(sha(foreignManifestBytes))",
            "origin":"mirrored","installedAt":"2027-01-01T00:00:00Z","futureField":5}]}
        """
        try canon(installsJSON).write(to: layout.installsJSON)
        let t = try tree(layout.installsJSON)
        return NewerWriterStore(store: store, layout: layout, manifestSha: manifestSha, foreignBlobs: [x, y], foreignManifest: foreignManifest,
                       foreignEntry: array(t["installed"])[1], foreignRequirement: array(t["requirements"])[1])
    }

    @Test func addRequirementAndGCKeepEverythingANewerWriterAdded() async throws {
        let f = try await newerWriterStore()
        // The unknown entry is not listed as installed by this client; the known one behaves as before.
        let seen = try await f.store.installs()
        #expect(seen.installed.map(\.modelId) == ["fake-model"] && seen.requirements.map(\.app) == ["app.a"])
        let resolved = try await f.store.resolve(modelId: "fake-model", variant: .q6, app: "app.a")
        try await f.store.release(resolved)

        try await f.store.mutateInstalls {
            $0.requirements.append(InstallRequirement(app: "app.b", modelId: "fake-model", variant: .q6, minRelease: 1))
        }
        let report = try await f.store.collectGarbage()
        #expect(report.removedBlobs.isEmpty && report.removedManifests.isEmpty)

        let t = try tree(f.layout.installsJSON)
        #expect(t["futureTopLevel"] == .object(["k": .array([.int(1), .int(2)])]))
        #expect(t["schema"]?.stringValue == "quantum-installs/1.1")
        let installed = array(t["installed"]), requirements = array(t["requirements"])
        #expect(installed.count == 2 && requirements.count == 3)
        #expect(installed[0]["channel"] == .string("beta"), "unknown field on a known entry")
        #expect(installed.contains(f.foreignEntry), "the entry with an unknown variant, verbatim")
        #expect(requirements[0]["pinned"] == .bool(true))
        #expect(requirements.contains(f.foreignRequirement))
        #expect(requirements.contains { $0["app"]?.stringValue == "app.b" })
        for digest in f.foreignBlobs { #expect(blobExists(f.layout, digest)) }
        #expect(FileManager.default.fileExists(atPath: f.foreignManifest.path))
    }

    @Test func removingEveryRequirementOfTheKnownModelNeverTouchesTheUnknownOne() async throws {
        let f = try await newerWriterStore()
        try await f.store.removeRequirements(app: "app.a")
        let report = try await f.store.collectGarbage()
        #expect(report.removedManifests == ["fake-model/q6/1.json"])
        #expect(report.removedBlobs.count == 4, "the four blobs of fake-model, not the two of the unknown entry")
        for digest in f.foreignBlobs { #expect(blobExists(f.layout, digest)) }
        #expect(FileManager.default.fileExists(atPath: f.foreignManifest.path))
        let t = try tree(f.layout.installsJSON)
        #expect(array(t["installed"]) == [f.foreignEntry])
        #expect(array(t["requirements"]) == [f.foreignRequirement])
        #expect(t["futureTopLevel"] != nil)
        #expect(try await f.store.installs().installed.isEmpty)
    }

    @Test func aRequirementThisClientCannotDecodeStillProtectsTheModelItNames() async throws {
        let f = try await newerWriterStore()
        // A newer writer changed the shape of the only requirement of fake-model: this client cannot decode it.
        var t = try tree(f.layout.installsJSON)
        guard case .object(var top) = t, case .object(var req) = array(t["requirements"])[0] else { Issue.record("fixture"); return }
        req["minRelease"] = .string("1")
        top["requirements"] = .array([.object(req), array(t["requirements"])[1]])
        t = .object(top)
        try CanonicalJSON.encode(t).write(to: f.layout.installsJSON)
        #expect(try await f.store.installs().requirements.isEmpty, "the fixture must leave no decodable requirement")
        let report = try await f.store.collectGarbage()
        #expect(report.removedBlobs.isEmpty && report.removedManifests.isEmpty)
        #expect(FileManager.default.fileExists(atPath: f.layout.manifestURL(modelId: "fake-model", variant: .q6, release: 1).path))
        // One that names no model: GC refuses and deletes nothing.
        req["modelId"] = nil
        top["requirements"] = .array([.object(req)])
        try CanonicalJSON.encode(.object(top)).write(to: f.layout.installsJSON)
        await #expect(throws: StoreError.corrupt(path: f.layout.installsJSON.path)) { _ = try await f.store.collectGarbage() }
        #expect(FileManager.default.fileExists(atPath: f.layout.manifestURL(modelId: "fake-model", variant: .q6, release: 1).path))
    }

    @Test func gcRefusesWhenAnUnknownEntrysBlobsCannotBeListed() async throws {
        let f = try await newerWriterStore()
        // The unknown entry's manifest no longer says which blobs it needs: GC cannot know what is safe to delete.
        try Data(#"{"schema":"quantum-model/2","somethingElse":1}"#.utf8).write(to: f.foreignManifest)
        var t = try tree(f.layout.installsJSON)
        guard case .object(var top) = t, case .object(var entry) = array(t["installed"])[1] else { return }
        entry["manifestSha256"] = .string(sha(Data(#"{"schema":"quantum-model/2","somethingElse":1}"#.utf8)))
        top["installed"] = .array([array(t["installed"])[0], .object(entry)])
        t = .object(top)
        try CanonicalJSON.encode(t).write(to: f.layout.installsJSON)
        try await f.store.removeRequirements(app: "app.a")
        await #expect(throws: StoreError.corrupt(path: f.foreignManifest.path)) { _ = try await f.store.collectGarbage() }
        // Nothing was deleted.
        #expect(blobExists(f.layout, f.foreignBlobs[0]))
        #expect(FileManager.default.fileExists(atPath: f.layout.manifestURL(modelId: "fake-model", variant: .q6, release: 1).path))
    }

    @Test func gcListsTheBlobsOfAKeptManifestItCannotDecodeFromItsRawJSON() async throws {
        let (store, layout) = try makeStore()
        let fake = FakeTransport()
        let built = try build(variants: [threeComponentSpec(.q6)], into: fake)
        _ = try await store.install(entry: built.entry, variant: .q6, app: "app.a", minRelease: 1,
                                    transport: GuardTransport(fake: fake), acceptLicense: yes)
        // A newer client rewrote the manifest with a precision this client does not know; the digests are where they were.
        guard case .object(var o) = try JSONValue(jsonData: built.manifestBytes[.q6]!), case .object(var comps)? = o["components"],
              case .object(var transformer)? = comps["transformer"] else { return }
        transformer["precision"] = .string("q5")
        comps["transformer"] = .object(transformer)
        o["components"] = .object(comps)
        let bytes = CanonicalJSON.encode(.object(o))
        #expect((try? ModelManifest.decode(from: bytes)) == nil, "the fixture must not decode")
        try bytes.write(to: layout.manifestURL(modelId: "fake-model", variant: .q6, release: 1))
        try await store.mutateInstalls { $0.installed[0].manifestSha256 = sha(bytes) }
        let blobsBefore = try FileManager.default.subpathsOfDirectory(atPath: layout.blobsDir.path).count
        let report = try await store.collectGarbage()
        #expect(report.removedBlobs.isEmpty && blobsBefore > 0)
    }

    @Test func storeJSONRewritesKeepWhatThisClientDoesNotOwn() async throws {
        let layout = StoreLayout(root: try freshDirectory())
        let hand = """
        {"schema":"quantum-store/1.1","createdAt":"2027-01-01T00:00:00Z","lastCatalogSequence":3,
         "futureField":{"a":[1,2]},"minClient":\(StoreClient.version)}
        """
        try canon(hand).write(to: layout.storeJSON)
        let store = ModelStore(layout: layout)
        let fake = FakeTransport()
        fake.register(try catalogueURL(), try canon(newerCatalogue))
        _ = try await CatalogueClient().refresh(store: store, transport: fake)  // writes lastCatalogSequence / lastCatalogSha256
        func check(_ label: String, bookmark: Bool) throws {
            let t = try tree(layout.storeJSON)
            #expect(t["futureField"] == .object(["a": .array([.int(1), .int(2)])]), "\(label)")
            #expect(t["minClient"] == .int(Int64(StoreClient.version)), "\(label)")
            #expect(t["schema"]?.stringValue == "quantum-store/1.1", "\(label)")
            #expect((t["blobRootBookmark"] != nil) == bookmark, "\(label)")
        }
        try check("after a catalogue refresh", bookmark: false)
        #expect(try tree(layout.storeJSON)["lastCatalogSequence"] == .int(7))
        let elsewhere = try freshDirectory()
        try await store.relocateBlobs(to: elsewhere)
        try check("after moving the blobs", bookmark: true)
        try await store.relocateBlobs(to: layout.root)
        try check("after moving them back", bookmark: false)
        try? FileManager.default.removeItem(at: elsewhere)
    }
}

// MARK: - K-I3 / K-I10: leases, download records, leftovers

@Suite struct HousekeepingCompatibilityTests {
    @Test func openSweepsAtomicLeftoversInLeasesAndDownloadsOnly() async throws {
        let layout = StoreLayout(root: try freshDirectory())
        let fm = FileManager.default
        for dir in [layout.leasesDir, layout.downloadsDir] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        let uuid = UUID().uuidString
        let leftovers = [layout.leasesDir.appendingPathComponent("12-app.json.tmp-\(uuid)"),
                         layout.downloadsDir.appendingPathComponent("12-app-model-q8.json.tmp-\(uuid)")]
        // Names that merely contain ".tmp-" are somebody's files (a model id may), as are the paused-download records.
        let keepers = [layout.downloadsDir.appendingPathComponent("12-app-odd.tmp-model-q8.json"),
                       layout.downloadsDir.appendingPathComponent("paused-com.example.json"),
                       layout.leasesDir.appendingPathComponent("12-app.json")]
        for u in leftovers + keepers { try Data("x".utf8).write(to: u) }
        try await ModelStore(layout: layout).open()
        for u in leftovers { #expect(!fm.fileExists(atPath: u.path), "\(u.lastPathComponent)") }
        for u in keepers { #expect(fm.fileExists(atPath: u.path), "\(u.lastPathComponent)") }
    }

    @Test func aDownloadRecordOfANewerWriterIsNeitherUsedNorDeleted() async throws {
        let (store, layout) = try makeStore()
        try await store.open()
        let start = try #require(LeaseFiles.ownStart)
        let newer = layout.downloadsDir.appendingPathComponent("\(getpid())-newer-model-q5.json")
        try Data("""
        {"schema":"quantum-download/1.2","pid":\(getpid()),"processStart":"\(start)","bundleId":"newer","modelId":"model",
         "variant":"q5","bytesDone":1,"bytesTotal":2,"startedAt":"t","futureField":true}
        """.utf8).write(to: newer)
        let garbage = layout.downloadsDir.appendingPathComponent("1-garbage.json")
        try Data("{nope".utf8).write(to: garbage)
        #expect(store.activeDownloads(excludingOwn: false).isEmpty)
        let tracker = try await store.claimDownload(modelId: "model", variant: .q8, bytesTotal: 10)
        tracker.finish()
        #expect(FileManager.default.fileExists(atPath: newer.path), "a newer writer's record is not ours to delete")
        #expect(!FileManager.default.fileExists(atPath: garbage.path))
    }

    @Test func aLeaseOfAHigherMajorIsUpdateRequiredAndAMinorStillProtects() async throws {
        let (store, layout) = try makeStore()
        try await store.open()
        let start = try #require(LeaseFiles.ownStart)
        let file = layout.leasesDir.appendingPathComponent("\(getpid())-newer.app.json")
        try Data(#"{"schema":"quantum-lease/2","pid":\#(getpid()),"processStart":"\#(start)","bundleId":"newer.app","held":[1]}"#.utf8).write(to: file)
        await #expect(throws: StoreError.updateRequired(.schema("quantum-lease/2"))) { _ = try await store.collectGarbage() }
        #expect(FileManager.default.fileExists(atPath: file.path))
        let minor = Data(#"{"schema":"quantum-lease/1.4","pid":\#(getpid()),"processStart":"\#(start)","bundleId":"newer.app","manifests":[],"installDigests":[],"future":1}"#.utf8)
        #expect(try Lease.decode(from: minor).bundleId == "newer.app")
        try minor.write(to: file)
        _ = try await store.collectGarbage()  // decodes, is live, protects nothing: GC runs
        #expect(FileManager.default.fileExists(atPath: file.path), "a live lease is kept")
    }
}

// MARK: - K-I7: space on the blob volume

@Suite struct BlobVolumeSpaceTests {
    private final class Asked: @unchecked Sendable {
        private let lock = NSLock(); private var urls: [URL] = []
        func add(_ u: URL) { lock.withLock { urls.append(u) } }
        var all: [URL] { lock.withLock { urls } }
    }

    @Test func freeSpaceAndVolumeNameAreAskedOfTheBlobRootNotTheMetadataRoot() {
        let root = URL(fileURLWithPath: "/tmp/metadata-root", isDirectory: true)
        let blobRoot = URL(fileURLWithPath: "/Volumes/External/blobs-root", isDirectory: true)
        let layout = StoreLayout(root: root, blobRoot: blobRoot)
        let asked = Asked()
        #expect(StoreVolume.freeBytes(layout: layout, freeSpace: { asked.add($0); return 42 }) == 42)
        #expect(StoreVolume.name(layout: layout, volumeName: { asked.add($0); return "External" }) == "External")
        #expect(asked.all == [blobRoot, blobRoot])
    }

    @Test func installRefusesBeforeTheFirstByteWhenTheBlobVolumeIsTooSmall() async throws {
        let layout = StoreLayout(root: try freshDirectory())
        let fake = FakeTransport()
        let spec = threeComponentSpec(.q6)
        let built = try build(variants: [spec], into: fake)
        let total = spec.files.reduce(Int64(0)) { $0 + Int64($1.data.count) }
        let asked = Asked()
        let store = ModelStore(layout: layout, freeSpace: { asked.add($0); return 1_000 })
        do {
            _ = try await store.install(entry: built.entry, variant: .q6, app: "app.a", minRelease: 1,
                                        transport: GuardTransport(fake: fake), acceptLicense: yes)
            Issue.record("the install must be refused")
        } catch StoreError.notEnoughSpace(let needed, let free, let volume) {
            #expect(needed == total && free == 1_000 && volume != nil)
        }
        #expect(fake.calls.allSatisfy { $0.url == built.manifestURL(.q6) }, "no blob byte may move")
        #expect(partFiles(layout).isEmpty && store.activeDownloads(excludingOwn: false).isEmpty)
        let installs = try await store.installs()
        #expect(installs.installed.isEmpty && installs.requirements.isEmpty)
        #expect(asked.all.allSatisfy { $0 == store.layout.blobRoot })
    }

    @Test func bytesAlreadyInPartFilesCountAsWritten() async throws {
        let layout = StoreLayout(root: try freshDirectory())
        let fake = FakeTransport()
        let spec = threeComponentSpec(.q6)
        let built = try build(variants: [spec], into: fake)
        let total = spec.files.reduce(Int64(0)) { $0 + Int64($1.data.count) }
        let transformer = try #require(spec.files.first { $0.logical == "transformer/w.bin" })
        let prefix = 200_000
        // The part of the biggest blob already holds its first 200 000 bytes.
        let seed = ModelStore(layout: layout)
        try await seed.open()
        try transformer.data.prefix(prefix).write(to: layout.tmpDir.appendingPathComponent(CanonicalJSON.sha256Hex(transformer.data) + ".part"))
        let missing = total - Int64(prefix)
        let tight = ModelStore(layout: layout, freeSpace: { _ in missing - 1 })
        await #expect(throws: StoreError.self) {
            _ = try await tight.install(entry: built.entry, variant: .q6, app: "app.a", minRelease: 1,
                                        transport: GuardTransport(fake: fake), acceptLicense: yes)
        }
        let exact = ModelStore(layout: layout, freeSpace: { _ in missing })
        let model = try await exact.install(entry: built.entry, variant: .q6, app: "app.a", minRelease: 1,
                                            transport: GuardTransport(fake: fake), acceptLicense: yes)
        #expect(model.modelId == "fake-model")
    }

    @Test func aFullDiskDuringAWriteIsTheSameTypedError() {
        #expect(StoreError.fromErrno(ENOSPC, path: "/x") == .notEnoughSpace(needed: nil, free: nil, volume: nil))
        #expect(StoreError.fromErrno(EDQUOT, path: "/x") == .notEnoughSpace(needed: nil, free: nil, volume: nil))
        #expect(StoreError.fromErrno(EIO, path: "/x") == .io(errno: EIO, path: "/x"))
    }
}

// MARK: - K-I8: texts

@Suite struct StoreErrorTextTests {
    private static let hex = String(repeating: "ab", count: 32)

    /// Exhaustive on purpose: a new case does not compile until it is listed here and sampled below.
    private static func index(_ e: StoreError) -> Int {
        switch e {
        case .integrity: 0
        case .io: 1
        case .corrupt: 2
        case .invalidDigest: 3
        case .notInstallable: 4
        case .licenseDeclined: 5
        case .http: 6
        case .noManifest: 7
        case .manifestMismatch: 8
        case .notCanonical: 9
        case .releaseConflict: 10
        case .notRequired: 11
        case .notInstalled: 12
        case .unknownPath: 13
        case .missingDependency: 14
        case .unreadableLease: 15
        case .storeOffline: 16
        case .busy: 17
        case .catalogueRollback: 18
        case .catalogueConflict: 19
        case .noAppGroup: 20
        case .downloadInProgress: 21
        case .updateRequired: 22
        case .notEnoughSpace: 23
        }
    }

    private static func index(_ e: FormatError) -> Int {
        switch e {
        case .malformed: 0
        case .unsupportedSchema: 1
        case .invalidModelId: 2
        case .invalidRelease: 3
        case .invalidPath: 4
        case .duplicatePath: 5
        case .invalidSHA256: 6
        case .invalidBytes: 7
        case .totalBytesMismatch: 8
        case .variantQuantizationMismatch: 9
        case .missingSource: 10
        case .unexpectedSource: 11
        case .invalidSourceRevision: 12
        case .missingProvenanceSources: 13
        case .invalidProvenanceSource: 14
        case .duplicateProvenanceSource: 15
        case .missingRemote: 16
        case .unexpectedRemote: 17
        case .fromNotAllowed: 18
        case .invalidSequence: 19
        case .duplicateModelId: 20
        case .invalidVariantKey: 21
        }
    }

    private static let storeSamples: [StoreError] = [
        .integrity("sha256 \(hex) != expected \(hex) (x)"), .io(errno: 28, path: "/Volumes/X (1)/tmp/\(hex).part"),
        .corrupt(path: "/a (b)/installs.json"), .invalidDigest(hex), .notInstallable(.localConversion), .licenseDeclined,
        .http(401), .http(403), .http(404), .http(429), .http(503), .http(418),
        .noManifest(.q8), .manifestMismatch("release 4 != catalogue 3"), .notCanonical,
        .releaseConflict(modelId: "m", variant: .q8, release: 1), .notRequired(app: "a", modelId: "m", variant: .q8),
        .notInstalled(modelId: "m", variant: .q8, minRelease: 2), .unknownPath("a/b"), .missingDependency("m"),
        .unreadableLease(path: "/x/1-a.json"), .storeOffline(volume: "Archive"), .storeOffline(volume: "unknown"), .busy,
        .catalogueRollback(have: 5, got: 4), .catalogueConflict, .noAppGroup("group.x"), .downloadInProgress(bundleId: "com.exalandru.qis"),
        .updateRequired(.schema("quantum-catalog/2")), .updateRequired(.storeClient(2)), .updateRequired(.minClient(2)),
        .notEnoughSpace(needed: 40_000_000_000, free: 3_000_000_000, volume: "Macintosh HD"),
        .notEnoughSpace(needed: nil, free: nil, volume: nil), .notEnoughSpace(needed: nil, free: nil, volume: "Archive"),
    ]

    private static let formatSamples: [FormatError] = [
        .malformed("typeMismatch(Swift.Int, Swift.DecodingError.Context(codingPath: [], \(hex)))"), .unsupportedSchema("quantum-catalog/0"),
        .invalidModelId("Bad_Id"), .invalidRelease(0), .invalidPath("../x"), .duplicatePath("a"), .invalidSHA256(path: "a"),
        .invalidBytes(path: "a"), .totalBytesMismatch(declared: 1, actual: 2), .variantQuantizationMismatch(variant: .native, hasQuantization: true),
        .missingSource(origin: .published), .unexpectedSource(origin: .localConversion), .invalidSourceRevision("zz"),
        .missingProvenanceSources, .invalidProvenanceSource(repo: "r", revision: "x"), .duplicateProvenanceSource(repo: "r", revision: "x"),
        .missingRemote(path: "a"), .unexpectedRemote(path: "a"), .fromNotAllowed(component: "c", origin: .published),
        .invalidSequence(0), .duplicateModelId("m"), .invalidVariantKey("q5"),
    ]

    private func check(_ text: String?, _ label: String) {
        guard let text else { Issue.record("no text for \(label)"); return }
        #expect(!text.isEmpty && text.hasSuffix("."), "\(label): \(text)")
        #expect(!text.contains("(") && !text.contains(")"), "\(label): \(text)")
        #expect(!text.lowercased().contains("errno") && !text.contains("Error") && !text.contains("StoreError") && !text.contains("FormatError"), "\(label): \(text)")
        #expect(text.range(of: "[0-9a-f]{64}", options: .regularExpression) == nil, "\(label): \(text)")
        #expect(!text.contains("—") && !text.contains("/"), "\(label): \(text)")
        #expect(text != label, "\(label)")
    }

    @Test func everyStoreErrorHasAPlainSentence() {
        #expect(Set(Self.storeSamples.map(Self.index)).count == 24, "every case is sampled")
        for e in Self.storeSamples { check(e.errorDescription, String(describing: e)) }
        // `localizedDescription` is what an app gets through `Error`: it must be the same sentence.
        for e in Self.storeSamples { #expect(e.localizedDescription == e.errorDescription) }
    }

    @Test func everyFormatErrorHasAPlainSentence() {
        #expect(Set(Self.formatSamples.map(Self.index)).count == 22, "every case is sampled")
        for e in Self.formatSamples { check(e.errorDescription, String(describing: e)) }
    }

    @Test func httpStatusesHaveTheirOwnSentences() {
        let text = { (c: Int) in StoreError.http(c).errorDescription ?? "" }
        #expect(Set([401, 403, 404, 429, 503, 418].map(text)).count == 6)
        #expect(text(401).contains("sign in") && text(404).contains("no longer available"))
        #expect(text(429).contains("busy") && text(503).contains("their side") == false && text(503).contains("on its side"))
        #expect(!text(404).contains("catalogue"))
    }

    @Test func aFullDiskSaysHowMuchAndWhatToDoNext() throws {
        let text = try #require(StoreError.notEnoughSpace(needed: 40_000_000_000, free: 3_000_000_000, volume: "Archive").errorDescription)
        #expect(text.contains("Archive") && text.contains("40 GB") && text.contains("3 GB") && text.contains("press Get"))
    }
}
