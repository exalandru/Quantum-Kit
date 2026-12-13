import Darwin
import Foundation

/// In-progress record of a download (spec §4.4): one file per (process, model, variant) under `downloads/`, written by
/// the downloading process, so another app or the Portal shows "Downloading in <App>…" instead of "Not installed" and
/// does not start the same download. It is live iff its process is (same rule as a lease, §5.1b); a record of a dead
/// process is ignored and removed by the next claim.
public struct DownloadRecord: Codable, Sendable, Hashable {
    public static let schemaIdentifier = "quantum-download/1"
    public var schema: String = DownloadRecord.schemaIdentifier
    public var pid: Int
    public var processStart: String
    public var bundleId: String
    public var modelId: String
    public var variant: Variant
    public var bytesDone: Int64
    public var bytesTotal: Int64
    public var startedAt: String

    public var fraction: Double { bytesTotal > 0 ? min(1, Double(bytesDone) / Double(bytesTotal)) : 0 }

    /// What a file of `downloads/` is to this client (schema tolerance, K-I3): a record it can use, a record of a newer
    /// writer it cannot decode (left alone: it is not this client's to delete), or garbage.
    enum Reading { case record(DownloadRecord), foreign, garbage }

    static func read(_ data: Data) -> Reading {
        if let r = try? JSONDecoder().decode(DownloadRecord.self, from: data) {
            return SchemaVersion.compare(r.schema, expected: schemaIdentifier) == .compatible ? .record(r) : .foreign
        }
        if let tree = try? JSONValue(jsonData: data), let schema = tree["schema"]?.stringValue,
           SchemaVersion.compare(schema, expected: schemaIdentifier) != .unsupported { return .foreign }
        return .garbage
    }

    var asLease: Lease { Lease(pid: pid, processStart: processStart, bundleId: bundleId) }
    var isLive: Bool { LeaseFiles.isLive(asLease) }

    static func fileName(pid: Int, bundleId: String, modelId: String, variant: Variant) -> String {
        func safe(_ s: String) -> String { s.replacingOccurrences(of: "/", with: "_") }
        return "\(pid)-\(safe(bundleId))-\(safe(modelId))-\(variant.rawValue).json"
    }
}

/// What a process was downloading when its user chose Quit (spec §4.4): `downloads/paused-<bundleId>.json`, read once on
/// the next launch, which offers to resume (the `.part` files are kept).
public struct PausedDownload: Codable, Sendable, Hashable {
    public var rowId: String?
    public var modelId: String
    public var variant: Variant
    public init(rowId: String?, modelId: String, variant: Variant) { self.rowId = rowId; self.modelId = modelId; self.variant = variant }
}

/// Keeps this process's record of one download current. `update` is throttled (a file write per call would flood the
/// readers' file watchers); `finish` removes the record.
public final class DownloadTracker: @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL
    private let root: URL
    private var record: DownloadRecord
    private var lastWrite: UInt64 = 0
    private var finished = false
    static let interval: UInt64 = 2_000_000_000

    init(url: URL, root: URL, record: DownloadRecord) { self.url = url; self.root = root; self.record = record }

    public func update(bytesDone: Int64) {
        lock.lock(); defer { lock.unlock() }
        guard !finished else { return }
        record.bytesDone = bytesDone
        let now = DispatchTime.now().uptimeNanoseconds
        guard now &- lastWrite >= Self.interval else { return }
        lastWrite = now
        Self.write(record, to: url)
    }

    public func finish() {
        lock.lock()
        let was = finished
        finished = true
        lock.unlock()
        guard !was else { return }
        unlink(url.path)
        StoreChanges.post(root: root)
    }

    static func write(_ r: DownloadRecord, to url: URL) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        // No fsync: a lost update only shows a slightly old byte count; atomic replace keeps readers safe.
        if let data = try? enc.encode(r) { try? data.write(to: url, options: .atomic) }
    }
}

extension StoreLayout {
    public var downloadsDir: URL { root.appendingPathComponent("downloads", isDirectory: true) }
}

extension ModelStore {
    /// Live downloads recorded in the store, by any process. `excludingOwn` leaves out this process's own (same pid and
    /// bundle id). Reads without the lock; undecodable and dead-process records are skipped.
    public nonisolated func activeDownloads(excludingOwn: Bool = true) -> [DownloadRecord] {
        let dir = rootLayout.downloadsDir
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        var out: [DownloadRecord] = []
        for n in names.sorted() where n.hasSuffix(".json") && !n.hasPrefix("paused-") {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent(n)),
                  case .record(let r) = DownloadRecord.read(data), r.isLive else { continue }
            if excludingOwn && r.pid == Int(getpid()) && r.bundleId == bundleId { continue }
            out.append(r)
        }
        return out
    }

    /// Registers this process as the downloader of (modelId, variant), under the store lock: removes records of dead
    /// processes, throws `downloadInProgress` when another live process already holds one for the same pair.
    /// Returns the tracker that keeps the record current; call `finish()` when the download ends, however it ends.
    public func claimDownload(modelId: String, variant: Variant, bytesTotal: Int64) async throws -> DownloadTracker {
        let layout = rootLayout, id = bundleId
        guard let start = LeaseFiles.ownStart else { throw StoreError.io(errno: errno, path: "proc_pidinfo(\(getpid()))") }
        let tracker = try await locked { () -> DownloadTracker in
            try BlobStore.makeDirectory(layout.downloadsDir)
            let fm = FileManager.default
            for n in (try? fm.contentsOfDirectory(atPath: layout.downloadsDir.path)) ?? [] where n.hasSuffix(".json") && !n.hasPrefix("paused-") {
                let u = layout.downloadsDir.appendingPathComponent(n)
                guard let data = try? Data(contentsOf: u) else { unlink(u.path); continue }
                let r: DownloadRecord
                switch DownloadRecord.read(data) {
                case .record(let record): r = record
                case .foreign: continue  // a newer writer's record: not ours to delete
                case .garbage: unlink(u.path); continue
                }
                if !r.isLive { unlink(u.path); continue }
                if r.modelId == modelId && r.variant == variant && !(r.pid == Int(getpid()) && r.bundleId == id) {
                    throw StoreError.downloadInProgress(bundleId: r.bundleId)
                }
            }
            let record = DownloadRecord(pid: Int(getpid()), processStart: start, bundleId: id, modelId: modelId, variant: variant,
                                        bytesDone: 0, bytesTotal: bytesTotal, startedAt: ISO8601DateFormatter().string(from: Date()))
            let url = layout.downloadsDir.appendingPathComponent(
                DownloadRecord.fileName(pid: record.pid, bundleId: id, modelId: modelId, variant: variant))
            DownloadTracker.write(record, to: url)
            return DownloadTracker(url: url, root: layout.root, record: record)
        }
        StoreChanges.post(root: layout.root)
        return tracker
    }

    // MARK: Paused downloads (quit during a download)

    private nonisolated func pausedURL() -> URL {
        rootLayout.downloadsDir.appendingPathComponent("paused-\(bundleId.replacingOccurrences(of: "/", with: "_")).json")
    }

    /// Remembers what this app was downloading when the user quit. An empty list removes the file. Synchronous: it runs
    /// from `applicationShouldTerminate`.
    public nonisolated func savePausedDownloads(_ items: [PausedDownload]) {
        let url = pausedURL()
        if items.isEmpty { unlink(url.path); return }
        try? FileManager.default.createDirectory(at: rootLayout.downloadsDir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(items) { try? data.write(to: url, options: .atomic) }
    }

    /// The downloads this app paused at its last quit; the record is consumed.
    public nonisolated func takePausedDownloads() -> [PausedDownload] {
        let url = pausedURL()
        defer { unlink(url.path) }
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([PausedDownload].self, from: data)) ?? []
    }
}
