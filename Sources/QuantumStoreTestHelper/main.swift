import Darwin
import Foundation
import QuantumStore

// Test-only helper driven by the QuantumStore tests. Not a product.
//   lock-append <root> <logfile> <tag> <holdMillis>
//   write-hang  <root>
//   relocate    <root> <newRoot>   (relocates the blobs; with QUANTUM_STORE_TEST_CRASH_AFTER_COMMIT=1 exits 9 after the commit)
//   churn <root> <iterations>   (rewrites installs.json, catalog.json with growing/shrinking content, then exits 0)
//   resolve-hold <root> <bundleId> <modelId> <variant> <app>   (resolves, prints READY, blocks until killed)

func fail(_ message: String) -> Never {
    fputs("QuantumStoreTestHelper: \(message)\n", stderr)
    exit(2)
}

func appendLine(_ line: String, to path: String) {
    let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o644)
    if fd < 0 { fail("cannot open log \(path)") }
    let bytes = Array((line + "\n").utf8)
    if write(fd, bytes, bytes.count) != bytes.count { fail("short write to log") }
    close(fd)
}

let args = CommandLine.arguments
guard args.count >= 2 else { fail("missing command") }

switch args[1] {
case "lock-append":
    guard args.count == 6, let hold = UInt32(args[5]) else { fail("usage: lock-append <root> <logfile> <tag> <holdMillis>") }
    let root = URL(fileURLWithPath: args[2], isDirectory: true)
    let log = args[3], tag = args[4]
    let store = ModelStore(layout: StoreLayout(root: root))
    do {
        try await store.open()
        try await store.lock.withExclusiveLock {
            appendLine("\(tag)-start", to: log)
            usleep(hold * 1000)
            appendLine("\(tag)-end", to: log)
        }
    } catch { fail("\(error)") }
case "write-hang":
    guard args.count == 3 else { fail("usage: write-hang <root>") }
    let store = ModelStore(layout: StoreLayout(root: URL(fileURLWithPath: args[2], isDirectory: true)))
    do {
        try await store.mutateInstalls { installs in
            installs.requirements.append(
                InstallRequirement(app: "hang.app", modelId: "hang-model", variant: .q8, minRelease: 1))
        }
    } catch { fail("\(error)") }
    fail("write-hang returned: the hang hook is not enabled")
case "relocate":
    guard args.count == 4 else { fail("usage: relocate <root> <newRoot>") }
    let store = ModelStore(layout: StoreLayout(root: URL(fileURLWithPath: args[2], isDirectory: true)))
    do {
        try await store.relocateBlobs(to: URL(fileURLWithPath: args[3], isDirectory: true))
    } catch { fail("\(error)") }
case "churn":
    guard args.count == 4, let n = Int(args[3]) else { fail("usage: churn <root> <iterations>") }
    let root = URL(fileURLWithPath: args[2], isDirectory: true)
    let store = ModelStore(layout: StoreLayout(root: root), bundleId: "churn")
    do {
        try await store.open()
        for i in 1...n {
            try await store.mutateInstalls { installs in
                installs.requirements = (0..<(i % 9)).map {
                    InstallRequirement(app: "app\($0)", modelId: "model-\($0)", variant: .q8, minRelease: i)
                }
            }
            let catalogue = Catalogue(sequence: i, generatedAt: "2026-12-11T00:00:00Z", models: [])
            try await store.lock.withExclusiveLock { try AtomicFile.write(try catalogue.canonicalData, to: store.layout.catalogJSON) }
        }
    } catch { fail("\(error)") }
case "resolve-hold":
    guard args.count == 7, let variant = Variant(rawValue: args[5]) else {
        fail("usage: resolve-hold <root> <bundleId> <modelId> <variant> <app>")
    }
    let store = ModelStore(layout: StoreLayout(root: URL(fileURLWithPath: args[2], isDirectory: true)), bundleId: args[3])
    do {
        _ = try await store.resolve(modelId: args[4], variant: variant, app: args[6])
        fputs("READY\n", stdout)
        fflush(stdout)
    } catch { fail("\(error)") }
    while true { pause() }
default:
    fail("unknown command \(args[1])")
}
