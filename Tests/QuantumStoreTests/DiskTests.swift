import CryptoKit
import Darwin
import Foundation
import Testing
import QuantumStore

// MARK: - Helpers

func freshDirectory(_ name: String = #function) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("quantumstore-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func helperURL() throws -> URL {
    // The helper is built next to the test bundle (`<products>/QuantumStoreTestHelper`); walk up from the
    // resource bundle, which may sit inside `X.xctest/Contents/Resources`.
    var dir = Bundle.module.bundleURL.deletingLastPathComponent()
    for _ in 0..<5 {
        let candidate = dir.appendingPathComponent("QuantumStoreTestHelper")
        if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        dir = dir.deletingLastPathComponent()
    }
    throw StoreError.io(errno: ENOENT, path: "QuantumStoreTestHelper near \(Bundle.module.bundleURL.path)")  // fail, never skip
}

/// Spawned helper processes: pid and termination description, for the report.
final class SpawnRecord: @unchecked Sendable {
    static let shared = SpawnRecord()
    private let lock = NSLock()
    private var entries: [String] = []
    func add(_ s: String) { lock.lock(); entries.append(s); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return entries }
}

struct ExitInfo: Sendable { var pid: Int32; var reason: Process.TerminationReason; var status: Int32 }

func spawn(_ args: [String], env: [String: String] = [:], stdout: Pipe? = nil) throws -> (Process, Task<ExitInfo, Never>) {
    let p = Process()
    p.executableURL = try helperURL()
    p.arguments = args
    var e = ProcessInfo.processInfo.environment
    for (k, v) in env { e[k] = v }
    p.environment = e
    if let stdout { p.standardOutput = stdout }
    let exit = AsyncStream<ExitInfo>.makeStream()
    p.terminationHandler = { proc in
        exit.continuation.yield(ExitInfo(pid: proc.processIdentifier, reason: proc.terminationReason, status: proc.terminationStatus))
        exit.continuation.finish()
    }
    try p.run()
    let pid = p.processIdentifier
    let waiter = Task<ExitInfo, Never> {
        var info = ExitInfo(pid: pid, reason: .exit, status: -1)
        for await i in exit.stream { info = i }
        print("SPAWNED helper pid=\(info.pid) cmd=\(args[0]) reason=\(info.reason == .exit ? "exit" : "signal") status=\(info.status)")
        SpawnRecord.shared.add("pid \(info.pid) \(args[0]) reason=\(info.reason == .exit ? "exit" : "signal") status=\(info.status)")
        return info
    }
    return (p, waiter)
}

/// Blocks (off the cooperative pool) until `marker` appears on the pipe.
func waitForLine(_ marker: String, on pipe: Pipe) async -> Bool {
    await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
        DispatchQueue.global().async {
            var seen = Data()
            while true {
                let chunk = pipe.fileHandleForReading.availableData   // blocks until data or EOF
                if chunk.isEmpty { c.resume(returning: false); return }
                seen.append(chunk)
                if String(decoding: seen, as: UTF8.self).contains(marker) { c.resume(returning: true); return }
            }
        }
    }
}

func sha256Hex(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

func samples(_ n: Int, seed: UInt8 = 7) -> Data {
    Data((0..<n).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) })
}

func sampleRequirement(_ tag: String) -> InstallRequirement {
    InstallRequirement(app: "com.example.\(tag)", modelId: "model-\(tag)", variant: .q6, minRelease: 3)
}

// MARK: - Cross-process lock

@Suite struct LockTests {
    @Test(arguments: 1...5) func twoProcessesSerialise(run: Int) async throws {
        let root = try freshDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ModelStore(layout: StoreLayout(root: root))
        try await store.open()
        let log = root.appendingPathComponent("log.txt").path
        let (_, wa) = try spawn(["lock-append", root.path, log, "A", "150"])
        let (_, wb) = try spawn(["lock-append", root.path, log, "B", "150"])
        let a = await wa.value, b = await wb.value
        #expect(a.reason == .exit && a.status == 0)
        #expect(b.reason == .exit && b.status == 0)
        let lines = try String(contentsOfFile: log, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(lines == ["A-start", "A-end", "B-start", "B-end"] || lines == ["B-start", "B-end", "A-start", "A-end"],
                "run \(run): \(lines)")
    }

    @Test func sameProcessAcquisitionsExclude() async throws {
        let root = try freshDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let lockURL = root.appendingPathComponent("store.lock")
        let events = EventLog()
        let lockA = FileLock(url: lockURL), lockB = FileLock(url: lockURL)
        let entered = AsyncStream<Void>.makeStream()
        let proceed = AsyncStream<Void>.makeStream()
        // Task 1 holds the lock until we release it via `proceed`; task 2 must wait for it.
        let t1 = Task {
            try await lockA.withExclusiveLock {
                events.add("1-enter")
                entered.continuation.yield()
                // blocking wait for the signal inside the critical section (no wall clock)
                let sem = DispatchSemaphore(value: 0)
                Task { for await _ in proceed.stream { break }; sem.signal() }
                sem.wait()
                events.add("1-exit")
            }
        }
        for await _ in entered.stream { break }
        let t2 = Task {
            try await lockB.withExclusiveLock {
                events.add("2-enter"); events.add("2-exit")
            }
        }
        proceed.continuation.yield()
        try await t1.value
        try await t2.value
        #expect(events.all == ["1-enter", "1-exit", "2-enter", "2-exit"])
    }

    @Test func manyConcurrentTasksDoNotOverlap() async throws {
        let root = try freshDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ModelStore(layout: StoreLayout(root: root))
        try await store.open()
        let counter = OverlapCounter()
        try await withThrowingTaskGroup(of: Void.self) { g in
            for _ in 0..<12 {
                g.addTask {
                    try await FileLock(url: root.appendingPathComponent("store.lock")).withExclusiveLock {
                        counter.enter(); usleep(2000); counter.exit()
                    }
                }
            }
            try await g.waitForAll()
        }
        #expect(counter.maxInside == 1)
        #expect(counter.total == 12)
    }
}

final class EventLog: @unchecked Sendable {
    private let l = NSLock(); private var e: [String] = []
    func add(_ s: String) { l.lock(); e.append(s); l.unlock() }
    var all: [String] { l.lock(); defer { l.unlock() }; return e }
}

final class OverlapCounter: @unchecked Sendable {
    private let l = NSLock(); private var inside = 0; private(set) var maxInside = 0; private(set) var total = 0
    func enter() { l.lock(); inside += 1; maxInside = max(maxInside, inside); total += 1; l.unlock() }
    func exit() { l.lock(); inside -= 1; l.unlock() }
}

// MARK: - Atomic metadata / crash safety

@Suite struct CrashSafetyTests {
    @Test func killedWriterLeavesPreviousInstalls() async throws {
        let root = try freshDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = StoreLayout(root: root)
        let store = ModelStore(layout: layout)
        try await store.mutateInstalls { $0.requirements.append(sampleRequirement("prev")) }
        let before = try Data(contentsOf: layout.installsJSON)
        let expected = try await store.installs()

        let out = Pipe()
        let (proc, waiter) = try spawn(["write-hang", root.path],
                                       env: ["QUANTUM_STORE_TEST_HANG_BEFORE_RENAME": "1"], stdout: out)
        let ready = await waitForLine("READY", on: out)
        #expect(ready, "helper never printed READY")
        kill(proc.processIdentifier, SIGKILL)
        let info = await waiter.value                       // reaps the child
        #expect(info.reason == .uncaughtSignal && info.status == SIGKILL)

        // The old file is intact and a tmp sibling is left behind.
        #expect(try Data(contentsOf: layout.installsJSON) == before)
        let reread = try await ModelStore(layout: layout).installs()
        #expect(reread == expected)
        func stale() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("installs.json.tmp-") }
        }
        #expect(try stale().count == 1, "witness needs a tmp file left by the killed writer")

        // Re-opening removes it (also proves the kernel released the dead process's flock).
        let reopened = ModelStore(layout: layout)
        try await reopened.open()
        #expect(try stale().isEmpty)
        #expect(try await reopened.installs() == expected)
    }

    @Test func atomicWriteReplacesWithoutLeavingTemporaries() throws {
        let root = try freshDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = root.appendingPathComponent("x.json")
        try AtomicFile.write(Data("one".utf8), to: f)
        try AtomicFile.write(Data("two".utf8), to: f)
        #expect(try String(contentsOf: f, encoding: .utf8) == "two")
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["x.json"])
    }
}

// MARK: - Blobs

@Suite struct BlobTests {
    func makeStore() throws -> (URL, ModelStore) {
        let root = try freshDirectory()
        return (root, ModelStore(layout: StoreLayout(root: root)))
    }

    func tmpFiles(_ layout: StoreLayout) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: layout.tmpDir.path)) ?? []
    }

    @Test func putPlacesImmutableBlob() async throws {
        let (root, store) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        try await store.open()
        let data = samples(5000)
        let sha = sha256Hex(data)
        let w = try store.blobs.makeWriter()
        try w.append(data.prefix(1234)); try w.append(data.dropFirst(1234))
        let vf = try w.finish()
        #expect(vf.sha256 == sha && vf.bytes == 5000)
        #expect(vf.url.deletingLastPathComponent().standardizedFileURL.path
                == store.layout.tmpDir.standardizedFileURL.path)
        try store.blobs.put(vf, expectedBytes: 5000, expectedSHA256: sha)
        let dest = root.appendingPathComponent("blobs/sha256/\(sha.prefix(2))/\(sha)")
        #expect(try store.blobs.url(for: sha).path == dest.path)
        #expect(store.blobs.contains(sha))
        #expect(try Data(contentsOf: dest) == data)
        let attrs = try FileManager.default.attributesOfItem(atPath: dest.path)
        #expect((attrs[.posixPermissions] as? Int) == 0o444)
        #expect(tmpFiles(store.layout).isEmpty)
    }

    @Test func wrongShaIsRejectedAndLeavesNothing() async throws {
        let (root, store) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        try await store.open()
        let data = samples(100)
        let w = try store.blobs.makeWriter()
        try w.append(data)
        let vf = try w.finish()
        let wrong = String(repeating: "ab", count: 32)
        #expect(throws: StoreError.self) { try store.blobs.put(vf, expectedBytes: 100, expectedSHA256: wrong) }
        do { try store.blobs.put(vf, expectedBytes: 100, expectedSHA256: wrong) } catch {
            // second call: the tmp file is already gone, but the digest check still fires first
            #expect(error is StoreError)
        }
        #expect(!store.blobs.contains(wrong))
        #expect(!store.blobs.contains(sha256Hex(data)))
        #expect(tmpFiles(store.layout).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: store.layout.blobsDir.appendingPathComponent("ab").path))

        // Wrong size, right digest: also integrity.
        let w2 = try store.blobs.makeWriter()
        try w2.append(data)
        let vf2 = try w2.finish()
        do {
            try store.blobs.put(vf2, expectedBytes: 99, expectedSHA256: vf2.sha256)
            Issue.record("expected integrity error")
        } catch let e as StoreError {
            guard case .integrity = e else { Issue.record("wrong case \(e)"); return }
        }
        #expect(tmpFiles(store.layout).isEmpty)
        #expect(!store.blobs.contains(vf2.sha256))
    }

    @Test func putIsIdempotent() async throws {
        let (root, store) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        try await store.open()
        let data = samples(777)
        let sha = sha256Hex(data)
        for _ in 0..<2 {
            let w = try store.blobs.makeWriter()
            try w.append(data)
            try store.blobs.put(try w.finish(), expectedBytes: 777, expectedSHA256: sha)
        }
        let dir = store.layout.blobsDir.appendingPathComponent(String(sha.prefix(2)))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == [sha])
        #expect(tmpFiles(store.layout).isEmpty)
    }

    @Test func verifyStreamsLargeFile() async throws {
        let (root, store) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        try await store.open()
        let data = samples(3 * 1024 * 1024)
        let ref = sha256Hex(data)
        // A file outside tmp/ is refused: put() would otherwise move a caller's file into blobs/.
        let outside = root.appendingPathComponent("outside.bin")
        try data.write(to: outside)
        #expect(throws: StoreError.io(errno: EXDEV, path: outside.path)) {
            try store.blobs.verify(file: outside, expectedBytes: Int64(data.count), expectedSHA256: ref)
        }
        let f = store.layout.tmpDir.appendingPathComponent("big.bin")
        try data.write(to: f)
        let vf = try store.blobs.verify(file: f, expectedBytes: Int64(data.count), expectedSHA256: ref)
        #expect(vf.sha256 == ref && vf.bytes == Int64(data.count))
        #expect(throws: StoreError.self) {
            try store.blobs.verify(file: f, expectedBytes: Int64(data.count), expectedSHA256: String(repeating: "0", count: 64))
        }
        #expect(throws: StoreError.self) {
            try store.blobs.verify(file: f, expectedBytes: Int64(data.count) - 1, expectedSHA256: ref)
        }
        // A verified file can be published.
        let tmp = store.layout.tmpDir.appendingPathComponent("in.part")
        try FileManager.default.moveItem(at: f, to: tmp)
        let vf2 = try store.blobs.verify(file: tmp, expectedBytes: Int64(data.count), expectedSHA256: ref)
        try store.blobs.put(vf2, expectedBytes: Int64(data.count), expectedSHA256: ref)
        #expect(store.blobs.contains(ref))
    }

    @Test func invalidDigestRejected() async throws {
        let (root, store) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(throws: StoreError.self) { try store.blobs.url(for: "../../etc/passwd") }
        #expect(throws: StoreError.self) { try store.blobs.url(for: String(repeating: "A", count: 64)) }
        #expect(!store.blobs.contains("zz"))
    }

    @Test func relocatedBlobRootKeepsTmpBesideBlobs() async throws {
        let root = try freshDirectory(), blobRoot = try freshDirectory()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: blobRoot) }
        // S5: the blob root now comes from store.json (relocation), not from the layout given to `init`.
        let store = ModelStore(layout: StoreLayout(root: root))
        try await store.open()
        try await store.relocateBlobs(to: blobRoot)
        let data = samples(10)
        let w = try store.blobs.makeWriter()
        try w.append(data)
        let vf = try w.finish()
        #expect(vf.url.standardizedFileURL.path.hasPrefix(blobRoot.standardizedFileURL.path + "/tmp/"))
        try store.blobs.put(vf, expectedBytes: 10, expectedSHA256: vf.sha256)
        #expect(FileManager.default.fileExists(atPath: blobRoot.appendingPathComponent("blobs/sha256/\(vf.sha256.prefix(2))/\(vf.sha256)").path))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("blobs").path))
    }
}

// MARK: - Installs round trip

@Suite struct InstallsTests {
    @Test func mutateRoundTripAndCanonicalBytes() async throws {
        let root = try freshDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = StoreLayout(root: root)
        let store = ModelStore(layout: layout)
        let req = sampleRequirement("a")
        let count = try await store.mutateInstalls { i -> Int in i.requirements.append(req); return i.requirements.count }
        #expect(count == 1)

        let other = ModelStore(layout: layout)
        let read = try await other.installs()
        #expect(read.requirements == [req])
        #expect(read.schema == "quantum-installs/1")
        let onDisk = try Data(contentsOf: layout.installsJSON)
        #expect(try read.canonicalData == onDisk)

        // store.json created with the default schema; layout directories exist.
        let info = try StoreInfo.decode(from: Data(contentsOf: layout.storeJSON))
        #expect(info.schema == "quantum-store/1")
        for d in [layout.manifestsDir, layout.leasesDir, layout.blobsDir, layout.tmpDir] {
            var isDir: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: d.path, isDirectory: &isDir) && isDir.boolValue)
        }
    }

    @Test func throwingBodyLeavesFileUntouched() async throws {
        let root = try freshDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = StoreLayout(root: root)
        let store = ModelStore(layout: layout)
        try await store.open()
        let before = try Data(contentsOf: layout.installsJSON)
        struct Boom: Error {}
        await #expect(throws: Boom.self) {
            try await store.mutateInstalls { i in i.requirements.append(sampleRequirement("x")); throw Boom() }
        }
        #expect(try Data(contentsOf: layout.installsJSON) == before)
    }

    @Test func concurrentMutationsAllLand() async throws {
        let root = try freshDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = StoreLayout(root: root)
        try await withThrowingTaskGroup(of: Void.self) { g in
            for n in 0..<8 {
                g.addTask {
                    // separate instances: only the flock serialises them
                    try await ModelStore(layout: layout).mutateInstalls { $0.requirements.append(sampleRequirement("t\(n)")) }
                }
            }
            try await g.waitForAll()
        }
        let all = try await ModelStore(layout: layout).installs()
        #expect(Set(all.requirements.map(\.app)).count == 8)
    }

    @Test func corruptInstallsReported() async throws {
        let root = try freshDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = StoreLayout(root: root)
        let store = ModelStore(layout: layout)
        try await store.open()
        try Data("{nope".utf8).write(to: layout.installsJSON)
        await #expect(throws: StoreError.corrupt(path: layout.installsJSON.path)) { try await store.installs() }
    }
}

// MARK: - Readers while another process rewrites the store files

@Suite struct ConcurrentReadTests {
    /// A second process rewrites `installs.json` and `catalog.json` over and over (temp + rename under the lock) while this
    /// process reads and decodes both without the lock, as an app does. Every read must return a complete document: a
    /// reader never sees a torn file nor a decode error. (The reader failures logged in QU's `make test-app` were not
    /// this; see build/agents/store-race/REPORT.md.)
    @Test func readersNeverSeeATornFileWhileAnotherProcessRewrites() async throws {
        let root = try freshDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let store = ModelStore(layout: StoreLayout(root: root), bundleId: "reader")
        try await store.open()
        let (child, exit) = try spawn(["churn", root.path, "400"])
        _ = child
        let reader = Task<(reads: Int, errors: [String]), Never> {
            var reads = 0; var errors: [String] = []
            while true {
                do {
                    let i = try await store.installs()
                    #expect(i.schema == Installs.schemaIdentifier)
                    _ = try await CatalogueClient().cached(store: store)
                    reads += 1
                } catch { errors.append("\(error)") }
                if Task.isCancelled { break }
                await Task.yield()
            }
            return (reads, errors)
        }
        let info = await exit.value
        reader.cancel()
        let (reads, errors) = await reader.value
        #expect(info.status == 0)
        #expect(errors.isEmpty, "reader errors: \(errors.prefix(3))")
        #expect(reads > 50, "the reader overlapped the writer (\(reads) reads)")
    }
}

// MARK: - JSONValue reports the real problem

@Suite struct JSONValueErrorTests {
    @Test func nonIntegerNumberIsNamedWithItsPath() {
        let json = Data(#"{"requirements":[{"app":"a","minRelease":1},{"app":"b","minRelease":1.5}],"installed":[]}"#.utf8)
        do { _ = try JSONValue(jsonData: json); Issue.record("must throw") } catch let DecodingError.dataCorrupted(ctx) {
            #expect(ctx.codingPath.map(\.stringValue) == ["requirements", "1", "minRelease"])
            #expect(ctx.debugDescription.contains("1.5") && ctx.debugDescription.contains("not an integer"))
        } catch { Issue.record("unexpected \(error)") }
    }

    @Test func codableInitNamesTheNumberNotTheLastCaseTried() {
        do { _ = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"a":[1,2.5]}"#.utf8)); Issue.record("must throw") }
        catch let DecodingError.dataCorrupted(ctx) { #expect(ctx.debugDescription.contains("2.5")) }
        catch { Issue.record("unexpected \(error)") }
    }

    @Test func malformedJSONIsReportedAsMalformed() {
        do { _ = try JSONValue(jsonData: Data(#"{"a":"#.utf8)); Issue.record("must throw") }
        catch let DecodingError.dataCorrupted(ctx) { #expect(ctx.debugDescription == "Malformed JSON") }
        catch { Issue.record("unexpected \(error)") }
    }

    @Test func mixedTreeRoundTripsLikeBefore() throws {
        let json = Data(#"{"b":true,"n":null,"i":-9223372036854775808,"m":9223372036854775807,"e":1e3,"s":"x\u00e9","a":[[],{}]}"#.utf8)
        let v = try JSONValue(jsonData: json)
        #expect(v["b"] == .bool(true) && v["n"] == .null && v["i"] == .int(Int64.min) && v["m"] == .int(Int64.max) && v["e"] == .int(1000))
        #expect(try JSONDecoder().decode(JSONValue.self, from: json) == v)
        #expect(throws: DecodingError.self) { try JSONValue(jsonData: Data("9223372036854775808".utf8)) }
    }
}
