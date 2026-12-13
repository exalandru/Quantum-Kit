import Darwin
import Foundation
import Testing
import QuantumStore

// MARK: - Helpers (S4)

private func digest(_ f: FileSpec) -> String { CanonicalJSON.sha256Hex(f.data) }

private func blobDigests(_ layout: StoreLayout) -> Set<String> {
    var out = Set<String>()
    let fm = FileManager.default
    for hh in (try? fm.contentsOfDirectory(atPath: layout.blobsDir.path)) ?? [] {
        for n in (try? fm.contentsOfDirectory(atPath: layout.blobsDir.appendingPathComponent(hh).path)) ?? [] { out.insert(n) }
    }
    return out
}

private func manifestExists(_ layout: StoreLayout, _ model: String, _ v: Variant, _ r: Int) -> Bool {
    FileManager.default.fileExists(atPath: layout.manifestURL(modelId: model, variant: v, release: r).path)
}

private func leaseFiles(_ layout: StoreLayout) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: layout.leasesDir.path)) ?? []).sorted()
}

/// Files of the two-variant fixture: `vae` and `LICENSE` are shared, the transformers are not.
private struct TwoVariants {
    var built: Built
    var shared: [FileSpec]
    var q8Only: FileSpec
    var q6Only: FileSpec
}

private func twoVariants(into fake: FakeTransport, modelId: String = "fake-model", release: Int = 1,
                         q6Seed: UInt8 = 12, q6Remote: String = "q6/transformer/w.bin") throws -> TwoVariants {
    let vae = FileSpec(remote: "common/vae.bin", logical: "vae/v.bin", component: "vae", data: pattern(100_000, seed: 2))
    let lic = FileSpec(remote: "LICENSE", logical: "LICENSE", component: nil, data: Data("license text".utf8))
    let q8 = FileSpec(remote: "q8/transformer/w.bin", logical: "transformer/w.bin", component: "transformer", data: pattern(200_000, seed: 11))
    let q6 = FileSpec(remote: q6Remote, logical: "transformer/w.bin", component: "transformer", data: pattern(150_000, seed: q6Seed))
    let built = try build(modelId: modelId, release: release, variants: [
        VariantSpec(variant: .q8, files: [q8, vae, lic]),
        VariantSpec(variant: .q6, files: [q6, vae, lic]),
    ], into: fake)
    return TwoVariants(built: built, shared: [vae, lic], q8Only: q8, q6Only: q6)
}

private func install(_ store: ModelStore, _ built: Built, _ v: Variant, app: String, minRelease: Int = 1,
                     _ fake: FakeTransport) async throws {
    _ = try await store.install(entry: built.entry, variant: v, app: app, minRelease: minRelease,
                                transport: GuardTransport(fake: fake), acceptLicense: yes)
}

/// Starts `t.bin`-style transports that block inside one file until the test opens the gate.
final class GateTransport: BlobTransport, @unchecked Sendable {
    let fake: FakeTransport
    let gateURL: String
    let after: Int
    let reached: AsyncStream<Void>
    private let reachedCont: AsyncStream<Void>.Continuation
    private let gate: AsyncStream<Void>
    private let gateCont: AsyncStream<Void>.Continuation

    init(fake: FakeTransport, gateURL: String, afterBytes: Int) {
        self.fake = fake; self.gateURL = gateURL; self.after = afterBytes
        (reached, reachedCont) = AsyncStream<Void>.makeStream()
        (gate, gateCont) = AsyncStream<Void>.makeStream()
    }

    func openGate() { gateCont.yield() }

    func fetch(_ url: URL, from offset: Int64) async throws -> TransportResponse {
        let inner = try await GuardTransport(fake: fake).fetch(url, from: offset)
        guard url.absoluteString == gateURL else { return inner }
        let after = self.after, reachedCont = self.reachedCont, gate = self.gate
        let body = AsyncThrowingStream<Data, Error> { cont in
            let t = Task {
                do {
                    var seen = 0
                    var opened = false
                    for try await chunk in inner.body {
                        cont.yield(chunk)
                        seen += chunk.count
                        if !opened && seen >= after {
                            opened = true
                            reachedCont.yield()
                            for await _ in gate { break }   // blocks until `openGate()` (no deadline)
                        }
                    }
                    cont.finish()
                } catch { cont.finish(throwing: error) }
            }
            cont.onTermination = { _ in t.cancel() }
        }
        return TransportResponse(startOffset: inner.startOffset, totalLength: inner.totalLength, body: body)
    }
}

// MARK: - Tests

@Suite struct ResolveGCTests {
    // 1
    @Test func resolveMapsEveryLogicalPathToItsBlob() async throws {
        let (store, layout) = try makeStore()
        let fake = FakeTransport()
        let spec = threeComponentSpec(.q6)
        let built = try build(variants: [spec], into: fake)
        try await install(store, built, .q6, app: "app.a", fake)

        let resolved = try await store.resolve(modelId: "fake-model", variant: .q6, app: "app.a")
        #expect(Set(resolved.allFiles.keys) == Set(spec.files.map(\.logical)))
        #expect(resolved.allFiles.count == 4)
        for f in spec.files {
            let url = try resolved.url(for: f.logical)
            #expect(url == (try BlobStore(layout: layout).url(for: digest(f))))
            #expect(try Data(contentsOf: url) == f.data)
        }
        #expect(throws: StoreError.unknownPath("nope/x.bin")) { try resolved.url(for: "nope/x.bin") }
        #expect(resolved.manifestSha256 == CanonicalJSON.sha256Hex(built.manifestBytes[.q6]!))
        #expect(resolved.manifest.modelId == "fake-model")

        // No requirement for another app → notRequired.
        await #expect(throws: StoreError.notRequired(app: "app.other", modelId: "fake-model", variant: .q6)) {
            _ = try await store.resolve(modelId: "fake-model", variant: .q6, app: "app.other")
        }
        // Requirement above every installed release → notInstalled.
        _ = try await store.mutateInstalls { $0.requirements.append(InstallRequirement(app: "app.hi", modelId: "fake-model", variant: .q6, minRelease: 5)) }
        await #expect(throws: StoreError.notInstalled(modelId: "fake-model", variant: .q6, minRelease: 5)) {
            _ = try await store.resolve(modelId: "fake-model", variant: .q6, app: "app.hi")
        }

        // Tampered manifest file → corrupt.
        let manifestPath = layout.manifestURL(modelId: "fake-model", variant: .q6, release: 1)
        var bytes = try Data(contentsOf: manifestPath)
        bytes.append(0x20)
        try bytes.write(to: manifestPath)
        await #expect(throws: StoreError.corrupt(path: manifestPath.path)) {
            _ = try await store.resolve(modelId: "fake-model", variant: .q6, app: "app.a")
        }
    }

    // 2
    @Test func leaseIsAMultiset() async throws {
        let layout = StoreLayout(root: try freshDirectory())
        let store = ModelStore(layout: layout, bundleId: "test.multiset")
        let fake = FakeTransport()
        let built = try build(variants: [threeComponentSpec(.q6)], into: fake)
        try await install(store, built, .q6, app: "app.a", fake)
        let sha = CanonicalJSON.sha256Hex(built.manifestBytes[.q6]!)

        let r1 = try await store.resolve(modelId: "fake-model", variant: .q6, app: "app.a")
        let r2 = try await store.resolve(modelId: "fake-model", variant: .q6, app: "app.a")
        let leaseURL = layout.leasesDir.appendingPathComponent("\(getpid())-test.multiset.json")
        var lease = try Lease.decode(from: Data(contentsOf: leaseURL))
        #expect(lease.manifests == [sha, sha])
        #expect(lease.schema == "quantum-lease/1" && lease.pid == Int(getpid()) && lease.bundleId == "test.multiset")
        #expect(lease.processStart.range(of: #"^\d+\.\d{6}$"#, options: .regularExpression) != nil)
        #expect(try Data(contentsOf: leaseURL) == lease.canonicalData)

        try await store.release(r1)
        lease = try Lease.decode(from: Data(contentsOf: leaseURL))
        #expect(lease.manifests == [sha])
        try await store.release(r2)
        #expect(!FileManager.default.fileExists(atPath: leaseURL.path))
        #expect(leaseFiles(layout).isEmpty)
    }

    // 3
    @Test func gcKeepsBlobsSharedWithARequiredVariant() async throws {
        let (store, layout) = try makeStore()
        let fake = FakeTransport()
        let m = try twoVariants(into: fake)
        try await install(store, m.built, .q8, app: "app.a", fake)
        try await install(store, m.built, .q6, app: "app.a", fake)
        #expect(blobDigests(layout).count == 4)

        try await store.removeRequirement(app: "app.a", modelId: "fake-model", variant: .q8)
        #expect(try await store.installs().installed.count == 2, "removeRequirement must not run GC")
        let report = try await store.collectGarbage()

        #expect(report.removedManifests == ["fake-model/q8/1.json"])
        #expect(Set(report.removedBlobs) == [digest(m.q8Only)])
        #expect(report.removedBlobCount == 1 && report.removedBlobBytes == Int64(m.q8Only.data.count))
        #expect(blobDigests(layout) == Set(([m.q6Only] + m.shared).map(digest)))
        #expect(!manifestExists(layout, "fake-model", .q8, 1))
        #expect(manifestExists(layout, "fake-model", .q6, 1))
        let installs = try await store.installs()
        #expect(installs.installed.map(\.variant) == [.q6])
        let resolved = try await store.resolve(modelId: "fake-model", variant: .q6, app: "app.a")
        for f in m.shared + [m.q6Only] { #expect(try Data(contentsOf: resolved.url(for: f.logical)) == f.data) }

        // removeRequirements(app:) drops every requirement of the app, and still no GC.
        try await store.removeRequirements(app: "app.a")
        let after = try await store.installs()
        #expect(after.requirements.isEmpty && after.installed.count == 1)
    }

    // 4
    @Test func updateKeepsReleaseHeldByALiveLeaseThenCollectsItAfterKill9() async throws {
        let (store, layout) = try makeStore()
        let fake = FakeTransport()
        let r1 = try twoVariants(into: fake)
        try await install(store, r1.built, .q6, app: "app.a", minRelease: 1, fake)
        let sha1 = CanonicalJSON.sha256Hex(r1.built.manifestBytes[.q6]!)

        // A separate process resolves release 1 and holds the lease.
        let out = Pipe()
        let (proc, waiter) = try spawn(["resolve-hold", layout.root.path, "helper.app", "fake-model", "q6", "app.a"], stdout: out)
        #expect(await waitForLine("READY", on: out), "helper never printed READY")
        let helperLease = layout.leasesDir.appendingPathComponent("\(proc.processIdentifier)-helper.app.json")
        #expect(try Lease.decode(from: Data(contentsOf: helperLease)).manifests == [sha1])

        // Release 2 shares vae + LICENSE with release 1, has a different transformer.
        let r2 = try twoVariants(into: fake, release: 2, q6Seed: 77, q6Remote: "q6/transformer/w2.bin")
        try await install(store, r2.built, .q6, app: "app.a", minRelease: 2, fake)
        let req = try await store.installs().requirements
        #expect(req == [InstallRequirement(app: "app.a", modelId: "fake-model", variant: .q6, minRelease: 2)])

        // Live lease → release 1 and all its blobs survive.
        let kept = try await store.collectGarbage()
        #expect(kept.removedManifests.isEmpty && kept.removedBlobs.isEmpty && kept.removedLeases.isEmpty)
        #expect(manifestExists(layout, "fake-model", .q6, 1) && manifestExists(layout, "fake-model", .q6, 2))
        #expect(blobDigests(layout).contains(digest(r1.q6Only)))

        // kill -9, reap.
        kill(proc.processIdentifier, SIGKILL)
        let info = await waiter.value
        #expect(info.reason == .uncaughtSignal && info.status == SIGKILL)

        let report = try await store.collectGarbage()
        #expect(report.removedManifests == ["fake-model/q6/1.json"])
        #expect(Set(report.removedBlobs) == [digest(r1.q6Only)])
        #expect(report.removedLeases == ["\(info.pid)-helper.app.json"])
        #expect(!manifestExists(layout, "fake-model", .q6, 1) && manifestExists(layout, "fake-model", .q6, 2))
        #expect(blobDigests(layout) == Set(([r2.q6Only] + r2.shared).map(digest)))
        #expect(leaseFiles(layout).isEmpty)
        let resolved = try await store.resolve(modelId: "fake-model", variant: .q6, app: "app.a")
        #expect(resolved.manifest.release == 2)
        #expect(try Data(contentsOf: resolved.url(for: "transformer/w.bin")) == r2.q6Only.data)
    }

    // 5
    @Test func staleLeasesAreIgnoredAndDeleted() async throws {
        let (store, layout) = try makeStore()
        let fake = FakeTransport()
        let m = try twoVariants(into: fake)
        try await install(store, m.built, .q8, app: "app.a", fake)
        try await install(store, m.built, .q6, app: "app.a", fake)
        try await store.removeRequirement(app: "app.a", modelId: "fake-model", variant: .q8)
        let q8sha = CanonicalJSON.sha256Hex(m.built.manifestBytes[.q8]!)

        // (a) live pid (ours) but a different process start.
        let wrongStart = Lease(pid: Int(getpid()), processStart: "1.000000", bundleId: "stale.start",
                               manifests: [q8sha], installDigests: [digest(m.q8Only)])
        try wrongStart.canonicalData.write(to: layout.leasesDir.appendingPathComponent("\(getpid())-stale.start.json"))
        // (b) dead pid: a child that was started and reaped.
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try child.run()
        child.waitUntilExit()
        let deadPid = child.processIdentifier
        print("SPAWNED /usr/bin/true pid=\(deadPid) (reaped)")
        #expect(kill(deadPid, 0) != 0)
        let dead = Lease(pid: Int(deadPid), processStart: "1.000000", bundleId: "stale.dead",
                         manifests: [q8sha], installDigests: [digest(m.q8Only)])
        try dead.canonicalData.write(to: layout.leasesDir.appendingPathComponent("\(deadPid)-stale.dead.json"))

        let report = try await store.collectGarbage()
        #expect(report.removedManifests == ["fake-model/q8/1.json"])
        #expect(Set(report.removedBlobs) == [digest(m.q8Only)])
        #expect(Set(report.removedLeases) == ["\(getpid())-stale.start.json", "\(deadPid)-stale.dead.json"])
        #expect(leaseFiles(layout).isEmpty)
    }

    // 6
    @Test func unreadableLeaseOfALiveProcessBlocksGCAndOfADeadOneIsDeleted() async throws {
        let (store, layout) = try makeStore()
        let fake = FakeTransport()
        let m = try twoVariants(into: fake)
        try await install(store, m.built, .q8, app: "app.a", fake)
        try await store.removeRequirement(app: "app.a", modelId: "fake-model", variant: .q8)
        try FileManager.default.createDirectory(at: layout.leasesDir, withIntermediateDirectories: true)
        // A newer lease schema written by a running process (ours): GC must refuse and delete nothing. The refusal is the typed
        // `updateRequired` (a newer major, K-I3); an undecodable lease of any other kind stays `unreadableLease`.
        let future = layout.leasesDir.appendingPathComponent("\(getpid())-com.example.newer.json")
        try Data(#"{"schema":"quantum-lease/2","pid":1}"#.utf8).write(to: future)
        await #expect(throws: StoreError.updateRequired(.schema("quantum-lease/2"))) { try await store.collectGarbage() }
        let broken = layout.leasesDir.appendingPathComponent("\(getpid())-com.example.broken.json")
        try Data("{nope".utf8).write(to: broken)
        try FileManager.default.removeItem(at: future)
        await #expect(throws: StoreError.unreadableLease(path: broken.path)) { try await store.collectGarbage() }
        try FileManager.default.removeItem(at: broken)
        try Data(#"{"schema":"quantum-lease/2","pid":1}"#.utf8).write(to: future)
        #expect(FileManager.default.fileExists(atPath: layout.manifestURL(modelId: "fake-model", variant: .q8, release: 1).path))
        #expect(store.blobs.contains(digest(m.q8Only)))
        // The same file under a dead pid is garbage, and GC proceeds.
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try child.run()
        child.waitUntilExit()
        let deadPid = child.processIdentifier
        try FileManager.default.removeItem(at: future)
        let deadFile = layout.leasesDir.appendingPathComponent("\(deadPid)-com.example.newer.json")
        try Data(#"{"schema":"quantum-lease/2","pid":1}"#.utf8).write(to: deadFile)
        let report = try await store.collectGarbage()
        #expect(report.removedManifests == ["fake-model/q8/1.json"])
        #expect(report.removedLeases == ["\(deadPid)-com.example.newer.json"])
    }

    @Test func installLeaseProtectsBlobsOfAnInstallInFlight() async throws {
        let layout = StoreLayout(root: try freshDirectory())
        let storeA = ModelStore(layout: layout, bundleId: "test.install")
        let storeB = ModelStore(layout: layout, bundleId: "test.install")
        let fake = FakeTransport()
        let first = FileSpec(remote: "q6/aaa/a.bin", logical: "aaa/a.bin", component: "aaa", data: pattern(70_000, seed: 5))
        let big = FileSpec(remote: "q6/transformer/big.bin", logical: "transformer/big.bin", component: "transformer",
                           data: pattern(3 * 1_048_576, seed: 9))
        let built = try build(variants: [VariantSpec(variant: .q6, files: [first, big])], into: fake)
        let gate = GateTransport(fake: fake, gateURL: fileURL(big.remote), afterBytes: 1_048_576)
        try await storeB.open()
        // An unreferenced blob that GC must delete (control: GC does collect unleased blobs).
        let junk = try storeB.blobs.makeWriter()
        try junk.append(pattern(1000, seed: 99))
        let junkFile = try junk.finish()
        try storeB.blobs.put(junkFile, expectedBytes: 1000, expectedSHA256: junkFile.sha256)

        let task = Task {
            try await storeA.install(entry: built.entry, variant: .q6, app: "app.a", minRelease: 1, transport: gate, acceptLicense: yes)
        }
        for await _ in gate.reached { break }   // the install is inside big.bin; `first` is already a blob

        #expect(try storeA.blobs.contains(digest(first)))
        let lease = try #require(await storeA.currentLease())
        #expect(Set(lease.installDigests) == [digest(first), digest(big)] && lease.manifests.isEmpty)

        let report = try await storeB.collectGarbage()
        #expect(report.removedBlobs == [junkFile.sha256], "only the unreferenced blob is collected")
        #expect(blobDigests(layout).contains(digest(first)))
        #expect(!manifestExists(layout, "fake-model", .q6, 1))

        gate.openGate()
        _ = try await task.value
        let resolved = try await storeA.resolve(modelId: "fake-model", variant: .q6, app: "app.a")
        #expect(try Data(contentsOf: resolved.url(for: "aaa/a.bin")) == first.data)
        #expect(try Data(contentsOf: resolved.url(for: "transformer/big.bin")) == big.data)
        let after = try #require(await storeA.currentLease())
        #expect(after.installDigests.isEmpty && after.manifests.count == 1)
        try await storeA.release(resolved)
        #expect(leaseFiles(layout).isEmpty)
    }

    // 6b
    @Test func failedInstallRemovesItsInstallLease() async throws {
        let (store, layout) = try makeStore()
        let fake = FakeTransport()
        let built = try build(variants: [threeComponentSpec(.q6)], into: fake)
        fake.corruptByte(fileURL("q6/transformer/w.bin"), at: 10)
        await #expect(throws: StoreError.self) {
            try await install(store, built, .q6, app: "app.a", fake)
        }
        #expect(leaseFiles(layout).isEmpty)
    }

    // 7
    @Test func orphanManifestFileIsRemoved() async throws {
        let (store, layout) = try makeStore()
        try await store.open()
        let dir = layout.manifestsDir.appendingPathComponent("ghost-model/q6", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: dir.appendingPathComponent("1.json"))
        let report = try await store.collectGarbage()
        #expect(report.removedManifests == ["ghost-model/q6/1.json"])
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("1.json").path))
    }

    // 8
    @Test func tmpPartsOlderThan24hAreCollectedOnlyWithAFreeLock() async throws {
        let (store, layout) = try makeStore()
        try await store.open()
        func make(_ name: String, ageHours: Double?) throws {
            let part = layout.tmpDir.appendingPathComponent(name)
            try Data("partial".utf8).write(to: part)
            try Data().write(to: URL(fileURLWithPath: part.path + ".lock"))
            if let ageHours {
                let t = Date().addingTimeInterval(-ageHours * 3600).timeIntervalSince1970
                var times = [timeval(tv_sec: Int(t), tv_usec: 0), timeval(tv_sec: Int(t), tv_usec: 0)]
                #expect(utimes(part.path, &times) == 0)
            }
        }
        try make("old-free.part", ageHours: 25)
        try make("old-held.part", ageHours: 25)
        try make("fresh.part", ageHours: nil)
        let held = open(layout.tmpDir.appendingPathComponent("old-held.part.lock").path, O_RDWR)
        #expect(held >= 0)
        #expect(flock(held, LOCK_EX | LOCK_NB) == 0)

        let report = try await store.collectGarbage()
        flock(held, LOCK_UN); close(held)
        #expect(report.removedParts == ["old-free.part"])
        let fm = FileManager.default
        let tmp = layout.tmpDir
        #expect(!fm.fileExists(atPath: tmp.appendingPathComponent("old-free.part").path))
        #expect(fm.fileExists(atPath: tmp.appendingPathComponent("old-held.part").path))
        #expect(fm.fileExists(atPath: tmp.appendingPathComponent("fresh.part").path))
        for lock in ["old-free.part.lock", "old-held.part.lock", "fresh.part.lock"] {
            #expect(fm.fileExists(atPath: tmp.appendingPathComponent(lock).path), "\(lock) must never be deleted")
        }
    }

    // 9
    @Test func verifyRemovesCorruptBlobAndEveryManifestReferencingIt() async throws {
        let (store, layout) = try makeStore()
        let fake = FakeTransport()
        let m = try twoVariants(into: fake)
        try await install(store, m.built, .q8, app: "app.a", fake)
        try await install(store, m.built, .q6, app: "app.a", fake)
        // Both models publish `q6/quantum-model.json`: build the second only after the first is installed.
        let other = try build(modelId: "other-model", variants: [VariantSpec(variant: .q6, files: [
            FileSpec(remote: "o/w.bin", logical: "w.bin", component: "transformer", data: pattern(5000, seed: 40))])], into: fake)
        try await install(store, other, .q6, app: "app.b", fake)
        let total = blobDigests(layout).count
        #expect(total == 5)

        let clean = try await store.verify()
        #expect(clean.checkedBlobs == 5 && clean.corruptBlobs.isEmpty && clean.removedManifests.isEmpty)

        // Flip one byte of the vae blob (shared by q8 and q6).
        let vae = m.shared[0]
        let path = try BlobStore(layout: layout).url(for: digest(vae)).path
        #expect(chmod(path, 0o644) == 0)
        var data = try Data(contentsOf: URL(fileURLWithPath: path))
        data[1234] ^= 0x01
        try data.write(to: URL(fileURLWithPath: path))
        #expect(chmod(path, 0o444) == 0)

        let report = try await store.verify()
        #expect(report.checkedBlobs == 5)
        #expect(report.corruptBlobs == [digest(vae)])
        #expect(Set(report.removedManifests) == ["fake-model/q8/1.json", "fake-model/q6/1.json"])
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(!manifestExists(layout, "fake-model", .q8, 1) && !manifestExists(layout, "fake-model", .q6, 1))
        #expect(manifestExists(layout, "other-model", .q6, 1))
        let installs = try await store.installs()
        #expect(installs.installed.map(\.modelId) == ["other-model"])
        #expect(Set(installs.requirements.map(\.modelId)) == ["fake-model", "other-model"] && installs.requirements.count == 3)
        await #expect(throws: StoreError.notInstalled(modelId: "fake-model", variant: .q6, minRelease: 1)) {
            _ = try await store.resolve(modelId: "fake-model", variant: .q6, app: "app.a")
        }
        let o = try await store.resolve(modelId: "other-model", variant: .q6, app: "app.b")
        #expect(try Data(contentsOf: o.url(for: "w.bin")) == pattern(5000, seed: 40))
    }

    // 10
    @Test func localConversionRegistration() async throws {
        let (store, layout) = try makeStore()
        let fake = FakeTransport()
        let dep = threeComponentSpec(.q6)
        let built = try build(variants: [dep], into: fake)
        let textFile = dep.files[2]               // text/t.bin in component text_encoder
        func local(fromSha: String? = nil, ownData: Data, ownSha: String? = nil) -> (ModelManifest, [String: Data]) {
            let own = FileEntry(path: "transformer/local.bin", bytes: Int64(ownData.count), sha256: ownSha ?? CanonicalJSON.sha256Hex(ownData))
            let from = FileEntry(path: textFile.logical, bytes: Int64(textFile.data.count), sha256: fromSha ?? digest(textFile))
            let m = ModelManifest(
                modelId: "conv-model", displayName: "Converted", variant: .q8, release: 1, origin: .localConversion,
                engine: Engine(family: "fake", formatVersion: 1, predicateVersion: 1),
                quantization: Quantization(recipe: "r", bits: 8, groupSize: 64, componentPrecision: [:]),
                provenance: Provenance(sources: [ProvenanceSource(repo: "org/upstream", revision: testRevision)], createdAt: "2026-12-05T00:00:00Z"),
                license: License(id: "lic-1", name: "Fake license", acceptance: .none, contentFilter: .none),
                requires: Requires(storeClient: 1),
                components: ["transformer": ComponentManifest(precision: .q8, files: [own]),
                             "text_encoder": ComponentManifest(precision: .q6, files: [from],
                                                               from: ComponentSource(modelId: "fake-model", variant: .q6, release: 1))],
                files: [:], totalBytes: own.bytes + from.bytes)
            return (m, [own.path: ownData])
        }
        func produce(_ data: Data) throws -> VerifiedFile {
            let w = try store.blobs.makeWriter()
            try w.append(data)
            return try w.finish()
        }
        let ownData = pattern(40_000, seed: 21)
        let (manifest, _) = local(ownData: ownData)
        try manifest.validate()

        // Dependency missing → missingDependency; nothing written.
        try await store.open()
        await #expect(throws: StoreError.missingDependency("fake-model/q6/1")) {
            _ = try await store.registerLocalConversion(manifest: manifest, files: ["transformer/local.bin": try produce(ownData)],
                                                        app: "conv.app", minRelease: 1, licenseAcceptedAt: nil)
        }
        let noInstalled = try await store.installs().installed.isEmpty
        #expect(blobDigests(layout).isEmpty && noInstalled)
        #expect(leaseFiles(layout).isEmpty)

        try await install(store, built, .q6, app: "app.a", fake)
        let before = blobDigests(layout)

        // `from` file whose sha differs from the dependency's manifest → refused.
        let (badFrom, _) = local(fromSha: CanonicalJSON.sha256Hex(Data("other".utf8)), ownData: ownData)
        await #expect(throws: StoreError.self) {
            _ = try await store.registerLocalConversion(manifest: badFrom, files: ["transformer/local.bin": try produce(ownData)],
                                                        app: "conv.app", minRelease: 1, licenseAcceptedAt: nil)
        }
        // A supplied file whose content does not match the manifest → integrity.
        do {
            _ = try await store.registerLocalConversion(manifest: manifest, files: ["transformer/local.bin": try produce(pattern(40_000, seed: 22))],
                                                        app: "conv.app", minRelease: 1, licenseAcceptedAt: nil)
            Issue.record("expected integrity error")
        } catch let e as StoreError {
            guard case .integrity = e else { Issue.record("expected integrity, got \(e)"); return }
        }
        // Missing and extra files → integrity.
        for files in [[String: VerifiedFile](), ["transformer/local.bin": try produce(ownData), "extra.bin": try produce(ownData)]] {
            do {
                _ = try await store.registerLocalConversion(manifest: manifest, files: files, app: "conv.app", minRelease: 1, licenseAcceptedAt: nil)
                Issue.record("expected integrity error")
            } catch let e as StoreError {
                guard case .integrity = e else { Issue.record("expected integrity, got \(e)"); return }
            }
        }
        #expect(blobDigests(layout) == before)
        #expect(try await store.installs().installed.count == 1)
        #expect(!manifestExists(layout, "conv-model", .q8, 1))

        // Success: the dependency's blob is shared, only the new file adds a blob.
        let record = try await store.registerLocalConversion(
            manifest: manifest, files: ["transformer/local.bin": try produce(ownData)],
            app: "conv.app", minRelease: 1, licenseAcceptedAt: "2026-12-05T10:00:00Z")
        #expect(record.origin == .localConversion && record.licenseId == "lic-1" && record.licenseAcceptedAt == "2026-12-05T10:00:00Z")
        #expect(record.manifestSha256 == (try manifest.manifestSha256))
        #expect(blobDigests(layout) == before.union([CanonicalJSON.sha256Hex(ownData)]))
        let resolved = try await store.resolve(modelId: "conv-model", variant: .q8, app: "conv.app")
        #expect(try Data(contentsOf: resolved.url(for: "transformer/local.bin")) == ownData)
        let depResolved = try await store.resolve(modelId: "fake-model", variant: .q6, app: "app.a")
        #expect(try resolved.url(for: textFile.logical) == depResolved.url(for: textFile.logical))
        #expect(try Data(contentsOf: layout.manifestURL(modelId: "conv-model", variant: .q8, release: 1)) == manifest.canonicalData)
        #expect(leaseFiles(layout).count == 1)  // only the resolve leases; the registration lease is gone
        let lease = try #require(await store.currentLease())
        #expect(lease.installDigests.isEmpty)

        // Even with the published dependency's requirement removed and GC run, the converted model keeps its blobs.
        try await store.release(resolved); try await store.release(depResolved)
        try await store.removeRequirements(app: "app.a")
        let gc = try await store.collectGarbage()
        #expect(gc.removedManifests == ["fake-model/q6/1.json"])
        let again = try await store.resolve(modelId: "conv-model", variant: .q8, app: "conv.app")
        #expect(try Data(contentsOf: again.url(for: textFile.logical)) == textFile.data)
    }

    // 11
    @Test func requirementTakesTheMaximumMinRelease() async throws {
        let (store, _) = try makeStore()
        let fake = FakeTransport()
        let built = try build(variants: [threeComponentSpec(.q6)], into: fake)
        try await install(store, built, .q6, app: "app", minRelease: 3, fake)
        try await install(store, built, .q6, app: "app", minRelease: 2, fake)
        #expect(try await store.installs().requirements == [InstallRequirement(app: "app", modelId: "fake-model", variant: .q6, minRelease: 3)])
        try await install(store, built, .q6, app: "app", minRelease: 4, fake)
        #expect(try await store.installs().requirements == [InstallRequirement(app: "app", modelId: "fake-model", variant: .q6, minRelease: 4)])
    }
}
