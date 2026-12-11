import Darwin
import Foundation
import Testing
@testable import QuantumStore

/// Counts events from any queue.
final class Tally: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var count: Int { lock.withLock { n } }
    func hit() { lock.withLock { n += 1 } }
}

private func pid(ofFinishedProcess: Void = ()) throws -> Int {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/true")
    try p.run(); p.waitUntilExit()
    return Int(p.processIdentifier)
}

private func waitUntil(_ seconds: Double = 5, _ cond: () -> Bool) async {
    let end = Date().addingTimeInterval(seconds)
    while !cond() && Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
}

/// Spec §4.4: change propagation, in-progress records, paused downloads.
@Suite struct StoreSyncTests {
    private func installable() throws -> (FakeTransport, Built, FileSpec) {
        let fake = FakeTransport()
        let big = FileSpec(remote: "q6/transformer/big.bin", logical: "transformer/big.bin", component: "transformer",
                           data: pattern(3 * 1_048_576, seed: 9))
        let lic = FileSpec(remote: "LICENSE", logical: "LICENSE", component: nil, data: Data("l".utf8))
        let built = try build(variants: [VariantSpec(variant: .q6, files: [big, lic])], into: fake)
        return (fake, built, big)
    }

    @Test func everyMutationPostsStoreChanged() async throws {
        let root = try freshDirectory()
        let store = ModelStore(layout: StoreLayout(root: root), bundleId: "app.a")
        try await store.open()
        let key = StoreChanges.key(root)
        let local = Tally(), distributed = Tally()
        let t1 = NotificationCenter.default.addObserver(forName: StoreChanges.notificationName, object: nil, queue: nil) { n in
            if n.userInfo?["root"] as? String == key { local.hit() }
        }
        let t2 = DistributedNotificationCenter.default().addObserver(forName: StoreChanges.notificationName, object: key, queue: nil) { _ in distributed.hit() }
        defer { NotificationCenter.default.removeObserver(t1); DistributedNotificationCenter.default().removeObserver(t2) }

        let (fake, built, _) = try installable()
        var last = local.count
        func expectPost(_ what: String) {
            #expect(local.count > last, "no storeChanged after \(what)")
            last = local.count
        }
        _ = try await store.install(entry: built.entry, variant: .q6, app: "app.a", minRelease: 1,
                                    transport: GuardTransport(fake: fake), acceptLicense: yes)
        expectPost("install")
        try await store.mutateInstalls { _ in }
        expectPost("mutateInstalls")
        try await store.removeRequirement(app: "app.a", modelId: "fake-model", variant: .q6)
        expectPost("remove requirement")
        _ = try await store.collectGarbage()
        expectPost("garbage collection")
        await waitUntil { distributed.count >= local.count }
        #expect(distributed.count >= 1, "the distributed centre got nothing")
    }

    @Test func observerFiresOncePerBurst() async throws {
        let root = try freshDirectory()
        let store = ModelStore(layout: StoreLayout(root: root), bundleId: "app.a")
        try await store.open()
        let fired = Tally()
        let observer = StoreChanges.observe(root: root, debounce: 0.25) { fired.hit() }
        defer { observer.cancel() }
        for _ in 0..<20 { StoreChanges.post(root: root) }       // 40 deliveries (local + distributed) …
        for i in 0..<5 { try Data("\(i)".utf8).write(to: root.appendingPathComponent("noise-\(i)")) }   // … and file events
        try await Task.sleep(for: .seconds(1.2))
        #expect(fired.count == 1)
        StoreChanges.post(root: root)                            // a later burst fires again
        await waitUntil { fired.count == 2 }
        try await Task.sleep(for: .milliseconds(600))
        #expect(fired.count == 2)
    }

    @Test func observerIgnoresOtherRoots() async throws {
        let a = try freshDirectory(), b = try freshDirectory()
        let fired = Tally()
        let observer = StoreChanges.observe(root: a, debounce: 0.1) { fired.hit() }
        defer { observer.cancel() }
        StoreChanges.post(root: b)
        try await Task.sleep(for: .milliseconds(700))
        #expect(fired.count == 0)
    }

    @Test func fileWatcherSeesAWriterThatNeverPosts() async throws {
        let root = try freshDirectory()
        let store = ModelStore(layout: StoreLayout(root: root), bundleId: "app.a")
        try await store.open()
        let fired = Tally()
        let observer = StoreChanges.observe(root: root, debounce: 0.1) { fired.hit() }
        defer { observer.cancel() }
        // An older build: replaces installs.json atomically, posts nothing.
        let empty = Installs(requirements: [InstallRequirement(app: "x", modelId: "m", variant: .q6, minRelease: 1)], installed: [])
        try AtomicFile.write(try empty.canonicalData, to: StoreLayout(root: root).installsJSON)
        await waitUntil { fired.count >= 1 }
        #expect(fired.count == 1)
    }

    @Test func twoStoreInstancesSeeEachOthersInstall() async throws {
        let root = try freshDirectory()
        let a = ModelStore(layout: StoreLayout(root: root), bundleId: "app.a")
        let b = ModelStore(layout: StoreLayout(root: root), bundleId: "app.b")
        try await a.open(); try await b.open()
        let fired = Tally()
        let observer = StoreChanges.observe(root: root, debounce: 0.1) { fired.hit() }
        defer { observer.cancel() }
        let (fake, built, _) = try installable()
        _ = try await a.install(entry: built.entry, variant: .q6, app: "app.a", minRelease: 1,
                                transport: GuardTransport(fake: fake), acceptLicense: yes)
        await waitUntil { fired.count >= 1 }
        #expect(fired.count >= 1)
        let seen = try await b.installs()
        #expect(seen.installed.map(\.modelId) == ["fake-model"])
        #expect(seen.requirements.map(\.app) == ["app.a"])
    }

    @Test func inProgressRecordIsVisibleToASecondInstanceAndBlocksDuplicates() async throws {
        let root = try freshDirectory()
        let layout = StoreLayout(root: root)
        let a = ModelStore(layout: layout, bundleId: "com.exalandru.qis")
        let b = ModelStore(layout: layout, bundleId: "com.exalandru.portal")
        try await a.open(); try await b.open()
        let (fake, built, big) = try installable()
        fake.pauseOnce(fileURL(big.remote), afterBytes: 1_048_576)
        let task = Task {
            try await a.install(entry: built.entry, variant: .q6, app: "com.exalandru.qis", minRelease: 1,
                                transport: GuardTransport(fake: fake), acceptLicense: yes)
        }
        await waitUntil { !b.activeDownloads().isEmpty }
        let seen = b.activeDownloads()
        #expect(seen.count == 1)
        #expect(seen.first?.bundleId == "com.exalandru.qis" && seen.first?.modelId == "fake-model" && seen.first?.variant == .q6)
        #expect(seen.first?.bytesTotal == Int64(3 * 1_048_576 + 1))
        #expect(a.activeDownloads().isEmpty)                      // own downloads are not "another app's"
        #expect(a.activeDownloads(excludingOwn: false).count == 1)
        // The second app is refused: no duplicate download of the same blobs.
        await #expect(throws: StoreError.downloadInProgress(bundleId: "com.exalandru.qis")) {
            _ = try await b.install(entry: built.entry, variant: .q6, app: "com.exalandru.portal", minRelease: 1,
                                    transport: GuardTransport(fake: fake), acceptLicense: yes)
        }
        task.cancel()
        _ = await task.result
        #expect(b.activeDownloads().isEmpty)                      // the record goes with the download
        #expect(!partFiles(layout).isEmpty)                       // the partial file stays (resume)
        // After it ended, the other app may download (and resumes the part).
        _ = try await b.install(entry: built.entry, variant: .q6, app: "com.exalandru.portal", minRelease: 1,
                                transport: GuardTransport(fake: fake), acceptLicense: yes)
        #expect(try await a.installs().installed.count == 1)
    }

    @Test func staleRecordOfADeadProcessIsIgnoredAndCleanedUp() async throws {
        let root = try freshDirectory()
        let layout = StoreLayout(root: root)
        let b = ModelStore(layout: layout, bundleId: "app.b")
        try await b.open()
        let dead = try pid()
        let record = DownloadRecord(pid: dead, processStart: "1.000000", bundleId: "app.dead", modelId: "m", variant: .q6,
                                    bytesDone: 5, bytesTotal: 10, startedAt: "2026-12-11T00:00:00Z")
        let deadFile = layout.downloadsDir.appendingPathComponent(DownloadRecord.fileName(pid: dead, bundleId: "app.dead", modelId: "m", variant: .q6))
        DownloadTracker.write(record, to: deadFile)
        // A live pid (this process) with a start time that is not its own: pid reuse must not fake liveness.
        var reused = record
        reused.pid = Int(getpid()); reused.bundleId = "app.reused"; reused.processStart = "1.000000"
        let reusedFile = layout.downloadsDir.appendingPathComponent(DownloadRecord.fileName(pid: reused.pid, bundleId: "app.reused", modelId: "m", variant: .q6))
        DownloadTracker.write(reused, to: reusedFile)
        #expect(b.activeDownloads().isEmpty)
        let tracker = try await b.claimDownload(modelId: "m", variant: .q6, bytesTotal: 10)   // not blocked by the stale ones
        #expect(!FileManager.default.fileExists(atPath: deadFile.path))
        #expect(!FileManager.default.fileExists(atPath: reusedFile.path))
        tracker.finish()
        #expect(b.activeDownloads(excludingOwn: false).isEmpty)
    }

    @Test func pausedDownloadsAreConsumedOnce() async throws {
        let root = try freshDirectory()
        let a = ModelStore(layout: StoreLayout(root: root), bundleId: "app.a")
        let other = ModelStore(layout: StoreLayout(root: root), bundleId: "app.other")
        try await a.open()
        a.savePausedDownloads([PausedDownload(rowId: "alpha", modelId: "alpha", variant: .q6)])
        #expect(other.takePausedDownloads().isEmpty)             // per bundle id
        #expect(a.activeDownloads(excludingOwn: false).isEmpty)  // a paused record is not a running download
        #expect(a.takePausedDownloads() == [PausedDownload(rowId: "alpha", modelId: "alpha", variant: .q6)])
        #expect(a.takePausedDownloads().isEmpty)
    }
}
