import Foundation
import Testing
@testable import QuantumStore

/// `ManifestReference.repoType` (K1 / spec §3.2): manifests hosted in a dataset repo.
@Suite struct ManifestRepoTypeTests {
    private func datasetEntry(_ built: Built, _ fake: FakeTransport, repoType: String?) throws -> CatalogueEntry {
        var entry = built.entry
        let bytes = try #require(built.manifestBytes[.q6])
        let datasetURL = "https://huggingface.co/datasets/\(testRepo)/resolve/\(testRevision)/q6/quantum-model.json"
        fake.register(datasetURL, bytes)
        entry.variants["q6"]?.manifest?.repoType = repoType
        return entry
    }

    @Test func urlsFollowRepoType() throws {
        let base = ManifestReference(repo: "o/r", revision: "abc", path: "m/q6/x.json", sha256: "s", bytes: 1)
        #expect(try HuggingFaceURL.resolve(manifest: base).absoluteString == "https://huggingface.co/o/r/resolve/abc/m/q6/x.json")
        var model = base; model.repoType = "model"
        #expect(try HuggingFaceURL.resolve(manifest: model) == HuggingFaceURL.resolve(manifest: base))
        var ds = base; ds.repoType = "dataset"
        #expect(try HuggingFaceURL.resolve(manifest: ds).absoluteString == "https://huggingface.co/datasets/o/r/resolve/abc/m/q6/x.json")
        var bad = base; bad.repoType = "space"
        #expect(throws: StoreError.manifestMismatch("unknown repoType space")) { try HuggingFaceURL.resolve(manifest: bad) }
    }

    @Test func absentWhenModelAndPresentWhenDataset() throws {
        let ref = ManifestReference(repo: "o/r", revision: "abc", path: "p", sha256: "s", bytes: 1)
        func catalogue(_ r: ManifestReference) -> Catalogue {
            Catalogue(sequence: 1, generatedAt: "2026-12-09T00:00:00Z", models: [CatalogueEntry(
                modelId: "m", displayName: "M", origin: .published, license: CatalogueLicense(id: "l", acceptance: .none),
                release: 1, variants: ["q6": CatalogueVariant(manifest: r)])])
        }
        let model = String(decoding: try catalogue(ref).canonicalData, as: UTF8.self)
        #expect(!model.contains("repoType"))
        // Golden bytes of a model-hosted reference: the keys written before the field existed, in canonical order.
        #expect(model.contains(#""manifest":{"bytes":1,"path":"p","repo":"o/r","revision":"abc","sha256":"s"}"#))
        var ds = ref; ds.repoType = "dataset"
        let dsText = String(decoding: try catalogue(ds).canonicalData, as: UTF8.self)
        #expect(dsText.contains(#""manifest":{"bytes":1,"path":"p","repo":"o/r","repoType":"dataset","revision":"abc","sha256":"s"}"#))
        let back = try Catalogue.decode(from: Data(dsText.utf8))
        #expect(back.models[0].variants["q6"]?.manifest?.repoType == "dataset")
    }

    @Test func unknownRepoTypeKeepsCatalogueDecodableButRefusesThatVariant() async throws {
        let (store, _) = try makeStore()
        let fake = FakeTransport()
        let built = try build(variants: [threeComponentSpec()], into: fake)
        let entry = try datasetEntry(built, fake, repoType: "space")
        let text = String(decoding: try Catalogue(sequence: 1, generatedAt: "x", models: [entry]).canonicalData, as: UTF8.self)
        #expect(try Catalogue.decode(from: Data(text.utf8)).models.count == 1)
        fake.resetCalls()
        await #expect(throws: StoreError.manifestMismatch("unknown repoType space")) {
            try await store.install(entry: entry, variant: .q6, app: "app.a", minRelease: 1,
                                    transport: GuardTransport(fake: fake), acceptLicense: yes)
        }
        #expect(fake.calls.isEmpty)
    }

    @Test func datasetManifestInstallsFromDatasetURLOnly() async throws {
        let (store, _) = try makeStore()
        let fake = FakeTransport()
        let spec = threeComponentSpec()
        let built = try build(variants: [spec], into: fake)
        let entry = try datasetEntry(built, fake, repoType: "dataset")
        fake.resetCalls()
        let model = try await store.install(entry: entry, variant: .q6, app: "app.a", minRelease: 1,
                                            transport: GuardTransport(fake: fake), acceptLicense: yes)
        let datasetURL = "https://huggingface.co/datasets/\(testRepo)/resolve/\(testRevision)/q6/quantum-model.json"
        #expect(fake.calls(to: datasetURL).count == 1)
        #expect(fake.calls(to: built.manifestURL(.q6)).isEmpty)
        #expect(model.manifestSha256 == CanonicalJSON.sha256Hex(built.manifestBytes[.q6]!))
    }

    @Test func modelRepoTypeStillUsesModelURL() async throws {
        let (store, _) = try makeStore()
        let fake = FakeTransport()
        let built = try build(variants: [threeComponentSpec()], into: fake)
        var entry = built.entry
        entry.variants["q6"]?.manifest?.repoType = "model"
        fake.resetCalls()
        _ = try await store.install(entry: entry, variant: .q6, app: "app.a", minRelease: 1,
                                    transport: GuardTransport(fake: fake), acceptLicense: yes)
        #expect(fake.calls(to: built.manifestURL(.q6)).count == 1)
    }
}
