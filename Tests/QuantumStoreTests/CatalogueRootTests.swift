import Darwin
import Foundation
import Testing
import QuantumStore

// MARK: - Helpers (S5)

private func real(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }

private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

private func allBlobs(under root: URL) -> Set<String> {
    var out = Set<String>()
    let base = root.appendingPathComponent("blobs/sha256")
    let fm = FileManager.default
    for hh in (try? fm.contentsOfDirectory(atPath: base.path)) ?? [] {
        for n in (try? fm.contentsOfDirectory(atPath: base.appendingPathComponent(hh).path)) ?? [] { out.insert(n) }
    }
    return out
}

private func storeInfo(_ layout: StoreLayout) throws -> StoreInfo {
    try StoreInfo.decode(from: Data(contentsOf: layout.storeJSON))
}

private func installThreeComponents(_ store: ModelStore, app: String = "app.a") async throws -> (VariantSpec, Built) {
    let fake = FakeTransport()
    let spec = threeComponentSpec(.q6)
    let built = try build(variants: [spec], into: fake)
    _ = try await store.install(entry: built.entry, variant: .q6, app: app, minRelease: 1,
                                transport: GuardTransport(fake: fake), acceptLicense: yes)
    return (spec, built)
}

/// Resolves and checks that every file is readable from under `blobRoot` with the right bytes.
private func expectResolves(_ store: ModelStore, _ spec: VariantSpec, under blobRoot: URL, app: String = "app.a") async throws {
    let resolved = try await store.resolve(modelId: "fake-model", variant: .q6, app: app)
    for f in spec.files {
        let url = try resolved.url(for: f.logical)
        #expect(real(url).hasPrefix(real(blobRoot) + "/blobs/sha256/"), "\(url.path) not under \(blobRoot.path)")
        #expect(try Data(contentsOf: url) == f.data)
    }
    try await store.release(resolved)
}

private func catalogueBytes(sequence: Int, generatedAt: String = "2026-12-05T10:00:00Z") throws -> (Data, Catalogue) {
    let built = try build(variants: [threeComponentSpec(.q6)], into: FakeTransport())
    let cat = Catalogue(sequence: sequence, generatedAt: generatedAt, models: [built.entry])
    return (try cat.canonicalData, cat)
}

private let catalogueURL = "https://huggingface.co/datasets/quantum-suite/quantum-catalog/resolve/main/catalog.json"

// MARK: - Catalogue client

@Suite struct CatalogueClientTests {
    private func transport(_ data: Data) -> FakeTransport {
        let t = FakeTransport()
        t.register(catalogueURL, data)
        return t
    }

    @Test func datasetUrlBuilder() throws {
        #expect(try HuggingFaceURL.resolveDataset(repo: "quantum-suite/quantum-catalog", revision: "main", path: "catalog.json").absoluteString
                == catalogueURL)
    }

    // 1
    @Test func acceptsCachesAndRefusesRollbackAndConflict() async throws {
        let (store, layout) = try makeStore()
        let client = CatalogueClient()
        #expect(try await client.cached(store: store) == nil)

        let (b5, c5) = try catalogueBytes(sequence: 5)
        let got = try await client.refresh(store: store, transport: transport(b5))
        #expect(got == c5)
        #expect(try Data(contentsOf: layout.catalogJSON) == b5)
        var info = try storeInfo(layout)
        #expect(info.lastCatalogSequence == 5 && info.lastCatalogSha256 == CanonicalJSON.sha256Hex(b5))
        #expect(try await client.cached(store: store) == c5)

        // Lower sequence → rollback; nothing changes.
        let (b4, _) = try catalogueBytes(sequence: 4)
        await #expect(throws: StoreError.catalogueRollback(have: 5, got: 4)) {
            _ = try await client.refresh(store: store, transport: self.transport(b4))
        }
        // Same sequence, different bytes → conflict.
        let (b5x, _) = try catalogueBytes(sequence: 5, generatedAt: "2026-12-06T10:00:00Z")
        #expect(b5x != b5)
        await #expect(throws: StoreError.catalogueConflict) {
            _ = try await client.refresh(store: store, transport: self.transport(b5x))
        }
        #expect(try Data(contentsOf: layout.catalogJSON) == b5)

        // Same bytes again → accepted.
        #expect(try await client.refresh(store: store, transport: transport(b5)) == c5)

        // Non-canonical bytes (valid JSON, extra whitespace) → refused, cache untouched.
        let (b6, _) = try catalogueBytes(sequence: 6)
        var spaced = b6
        spaced.append(0x0A)
        await #expect(throws: StoreError.notCanonical) {
            _ = try await client.refresh(store: store, transport: self.transport(spaced))
        }
        #expect(try Data(contentsOf: layout.catalogJSON) == b5)
        info = try storeInfo(layout)
        #expect(info.lastCatalogSequence == 5)

        // A higher sequence is accepted.
        #expect(try await client.refresh(store: store, transport: transport(b6)).sequence == 6)
        #expect(try storeInfo(layout).lastCatalogSequence == 6)
    }

    @Test func persistedSequenceSurvivesANewStoreInstance() async throws {
        let layout = StoreLayout(root: try freshDirectory())
        let client = CatalogueClient()
        let (b7, c7) = try catalogueBytes(sequence: 7)
        _ = try await client.refresh(store: ModelStore(layout: layout), transport: transport(b7))

        let fresh = ModelStore(layout: layout)
        let (b6, _) = try catalogueBytes(sequence: 6)
        await #expect(throws: StoreError.catalogueRollback(have: 7, got: 6)) {
            _ = try await client.refresh(store: fresh, transport: self.transport(b6))
        }
        #expect(try await client.cached(store: fresh) == c7)
    }

    @Test func invalidCatalogueAndOversizeAreRefused() async throws {
        let (store, _) = try makeStore()
        let client = CatalogueClient()
        // sequence 0 violates the catalogue rules.
        let bad = try Catalogue(sequence: 0, generatedAt: "x", models: []).canonicalData
        await #expect(throws: FormatError.invalidSequence(0)) {
            _ = try await client.refresh(store: store, transport: self.transport(bad))
        }
        // Body larger than 16 MiB.
        let huge = Data(count: CatalogueClient.maxBytes + 1)
        await #expect(throws: (any Error).self) {
            _ = try await client.refresh(store: store, transport: self.transport(huge))
        }
        #expect(try await client.cached(store: store) == nil)
    }
}

// MARK: - Blob relocation / offline

@Suite struct RelocationTests {
    // 2
    @Test func roundTripToAnotherDirectoryAndBack() async throws {
        let (store, layout) = try makeStore()
        let other = try freshDirectory()
        defer { try? FileManager.default.removeItem(at: layout.root); try? FileManager.default.removeItem(at: other) }
        let (spec, _) = try await installThreeComponents(store)
        let digests = allBlobs(under: layout.root)
        #expect(digests.count == 4)
        try await expectResolves(store, spec, under: layout.root)

        try await store.relocateBlobs(to: other)
        #expect(allBlobs(under: other) == digests)
        #expect(!exists(layout.root.appendingPathComponent("blobs")) && !exists(layout.root.appendingPathComponent("tmp")))
        #expect(real(store.layout.blobRoot) == real(other))
        var info = try storeInfo(layout)
        #expect(info.blobRootBookmark != nil && info.oldBlobRootBookmark == nil)
        try await expectResolves(store, spec, under: other)
        for d in digests {   // blobs stay immutable
            var st = stat()
            #expect(stat(other.appendingPathComponent("blobs/sha256/\(d.prefix(2))/\(d)").path, &st) == 0 && (st.st_mode & 0o777) == 0o444)
        }

        // A second instance (a second process in real life) sees the relocation.
        let second = ModelStore(layout: StoreLayout(root: layout.root))
        try await expectResolves(second, spec, under: other)

        // Back to the store root: bookmark cleared, blobs in the root, none in `other`.
        try await store.relocateBlobs(to: layout.root)
        #expect(allBlobs(under: layout.root) == digests)
        #expect(!exists(other.appendingPathComponent("blobs")) && !exists(other.appendingPathComponent("tmp")))
        info = try storeInfo(layout)
        #expect(info.blobRootBookmark == nil && info.oldBlobRootBookmark == nil)
        try await expectResolves(store, spec, under: layout.root)
        try await expectResolves(second, spec, under: layout.root)
        // Relocating to where the blobs already are is a no-op.
        try await store.relocateBlobs(to: layout.root)
        #expect(allBlobs(under: layout.root) == digests)
    }

    // 3
    @Test func crashAfterCommitIsFinishedByTheNextOpen() async throws {
        let (store, layout) = try makeStore()
        let other = try freshDirectory()
        defer { try? FileManager.default.removeItem(at: layout.root); try? FileManager.default.removeItem(at: other) }
        let (spec, _) = try await installThreeComponents(store)
        let digests = allBlobs(under: layout.root)

        let (proc, waiter) = try spawn(["relocate", layout.root.path, other.path],
                                       env: ["QUANTUM_STORE_TEST_CRASH_AFTER_COMMIT": "1"])
        _ = proc
        let info = await waiter.value                        // reaps the child
        #expect(info.reason == .exit && info.status == 9)

        // State right after the crash: committed, old copy not yet deleted.
        let crashed = try storeInfo(layout)
        #expect(crashed.oldBlobRootBookmark == "root" && crashed.blobRootBookmark != nil)
        #expect(exists(layout.root.appendingPathComponent("blobs/sha256")), "witness needs the old blobs still present")
        #expect(allBlobs(under: other) == digests)

        let reopened = ModelStore(layout: StoreLayout(root: layout.root))
        try await reopened.open()
        #expect(!exists(layout.root.appendingPathComponent("blobs")) && !exists(layout.root.appendingPathComponent("tmp")))
        #expect(try storeInfo(layout).oldBlobRootBookmark == nil)
        #expect(allBlobs(under: other) == digests)
        try await expectResolves(reopened, spec, under: other)
    }

    // 4
    @Test func failureBeforeCommitLeavesTheOldStoreIntact() async throws {
        let (store, layout) = try makeStore()
        let other = try freshDirectory()
        defer { try? FileManager.default.removeItem(at: layout.root); try? FileManager.default.removeItem(at: other) }
        let (spec, _) = try await installThreeComponents(store)
        let digests = allBlobs(under: layout.root)
        let before = try Data(contentsOf: layout.storeJSON)

        // The blob that is copied last (sorted order), so earlier blobs are already copied when it fails.
        let last = digests.sorted { ($0.prefix(2), $0) < ($1.prefix(2), $1) }.last!
        let victim = layout.root.appendingPathComponent("blobs/sha256/\(last.prefix(2))/\(last)")
        #expect(chmod(victim.path, 0o000) == 0)
        var failed = false
        do { try await store.relocateBlobs(to: other) } catch { failed = true }
        #expect(chmod(victim.path, 0o444) == 0)
        #expect(failed, "relocation must fail when a blob cannot be read")

        #expect(try Data(contentsOf: layout.storeJSON) == before)
        #expect(!exists(other.appendingPathComponent("blobs")), "the partial copy is removed")
        #expect(!exists(other.appendingPathComponent("tmp")))
        #expect(allBlobs(under: layout.root) == digests)
        #expect(real(store.layout.blobRoot) == real(layout.root))
        try await expectResolves(store, spec, under: layout.root)
    }

    // 5 (partial, see report: a renamed directory is followed by the bookmark, so only a deleted one is offline)
    @Test func unreachableBlobRootIsOfflineButMetadataStaysReadable() async throws {
        let (store, layout) = try makeStore()
        let other = try freshDirectory()
        defer { try? FileManager.default.removeItem(at: layout.root); try? FileManager.default.removeItem(at: other) }
        let (spec, _) = try await installThreeComponents(store)
        try await store.relocateBlobs(to: other)
        let installedBefore = try await store.installs()
        try FileManager.default.removeItem(at: other)    // the volume is gone

        let offline = ModelStore(layout: StoreLayout(root: layout.root))
        try await offline.open()                                           // open succeeds for metadata
        #expect(try await offline.installs() == installedBefore)
        func isOffline(_ body: () async throws -> Void) async -> Bool {
            do { try await body() } catch StoreError.storeOffline { return true } catch { return false }
            return false
        }
        #expect(await isOffline { _ = try await offline.resolve(modelId: "fake-model", variant: .q6, app: "app.a") })
        #expect(await isOffline { _ = try await offline.collectGarbage() })
        #expect(await isOffline { _ = try await offline.verify() })
        #expect(await isOffline { try await offline.relocateBlobs(to: layout.root) })
        let fake = FakeTransport()
        let built = try build(modelId: "other-model", variants: [spec], into: fake)
        #expect(await isOffline {
            _ = try await offline.install(entry: built.entry, variant: .q6, app: "app.b", minRelease: 1,
                                          transport: GuardTransport(fake: fake), acceptLicense: yes)
        })
        let after = try await offline.installs()
        #expect(after == installedBefore, "a refused install changes nothing")
        // The store.json still records the relocation (nothing was rewritten).
        #expect(try storeInfo(layout).blobRootBookmark != nil)
    }

    // Characterisation for witness 5: the bookmark follows a rename within the volume.
    @Test func renamedBlobRootIsFollowedAndTheStaleBookmarkRefreshed() async throws {
        let (store, layout) = try makeStore()
        let other = try freshDirectory()
        let renamed = other.deletingLastPathComponent().appendingPathComponent("renamed-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: layout.root)
            try? FileManager.default.removeItem(at: other); try? FileManager.default.removeItem(at: renamed)
        }
        let (spec, _) = try await installThreeComponents(store)
        try await store.relocateBlobs(to: other)
        let bookmarkBefore = try #require(try storeInfo(layout).blobRootBookmark)
        try FileManager.default.moveItem(at: other, to: renamed)

        let reopened = ModelStore(layout: StoreLayout(root: layout.root))
        try await expectResolves(reopened, spec, under: renamed)
        #expect(try storeInfo(layout).blobRootBookmark != bookmarkBefore, "stale bookmark re-created")
    }

    // 6
    @Test func relocationIsRefusedWhileAnInstallIsInProgress() async throws {
        let layout = StoreLayout(root: try freshDirectory())
        let other = try freshDirectory()
        defer { try? FileManager.default.removeItem(at: layout.root); try? FileManager.default.removeItem(at: other) }
        let store = ModelStore(layout: layout, bundleId: "test.busy")
        let fake = FakeTransport()
        let first = FileSpec(remote: "q6/aaa/a.bin", logical: "aaa/a.bin", component: "aaa", data: pattern(70_000, seed: 5))
        let big = FileSpec(remote: "q6/transformer/big.bin", logical: "transformer/big.bin", component: "transformer",
                           data: pattern(3 * 1_048_576, seed: 9))
        let built = try build(variants: [VariantSpec(variant: .q6, files: [first, big])], into: fake)
        let gate = GateTransport(fake: fake, gateURL: fileURL(big.remote), afterBytes: 1_048_576)
        let task = Task {
            try await store.install(entry: built.entry, variant: .q6, app: "app.a", minRelease: 1, transport: gate, acceptLicense: yes)
        }
        for await _ in gate.reached { break }
        let lease = try #require(await store.currentLease())
        #expect(!lease.installDigests.isEmpty)

        let other2 = ModelStore(layout: layout, bundleId: "test.other")
        await #expect(throws: StoreError.busy) { try await other2.relocateBlobs(to: other) }
        #expect(!exists(other.appendingPathComponent("blobs")))
        #expect(try storeInfo(layout).blobRootBookmark == nil)

        gate.openGate()
        _ = try await task.value
        // A resolved (loaded) model also blocks relocation until released.
        let resolved = try await store.resolve(modelId: built.entry.modelId, variant: .q6, app: "app.a")
        await #expect(throws: StoreError.busy) { try await other2.relocateBlobs(to: other) }
        try await store.release(resolved)
        try await other2.relocateBlobs(to: other)       // allowed once nothing is in use
        #expect(real(other2.layout.blobRoot) == real(other))
    }
}
