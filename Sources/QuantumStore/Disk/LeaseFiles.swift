import Darwin
import Foundation

/// Lease files under `leases/` (spec §5.1b). Every function that writes MUST run under the store lock.
enum LeaseFiles {
    /// `"<sec>.<usec zero-padded to 6>"` from `proc_pidinfo(PROC_PIDTBSDINFO)`; nil if unreadable.
    static func processStart(pid: Int32) -> String? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let n = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard n == size else { return nil }
        return "\(info.pbi_start_tvsec)." + String(format: "%06llu", UInt64(info.pbi_start_tvusec))
    }

    static let ownStart: String? = processStart(pid: getpid())

    static func pidExists(_ pid: Int32) -> Bool {
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }

    /// `<pid>-<bundleId>.json` → pid.
    static func pid(fromFileName name: String) -> Int32? {
        guard let dash = name.firstIndex(of: "-") else { return nil }
        return Int32(name[name.startIndex..<dash])
    }

    /// Live iff the pid exists (`kill(pid,0)` succeeds or fails with EPERM) and its start time equals.
    static func isLive(_ lease: Lease) -> Bool {
        guard lease.pid > 0, lease.pid <= Int(Int32.max) else { return false }
        let pid = Int32(lease.pid)
        if !pidExists(pid) { return false }
        guard let start = processStart(pid: pid) else { return false }
        return start == lease.processStart
    }

    static func url(_ layout: StoreLayout, pid: Int32, bundleId: String) -> URL {
        let safe = bundleId.replacingOccurrences(of: "/", with: "_")
        return layout.leasesDir.appendingPathComponent("\(pid)-\(safe).json")
    }

    /// What to throw for a lease file of a running process that cannot be decoded: `updateRequired` when it is a newer
    /// schema major (the app that wrote it needs a newer Kit than this one reads), else `unreadableLease`. Either way the
    /// caller refuses to delete anything: what that lease protects is unknown.
    static func unreadableError(_ url: URL) -> StoreError {
        if let data = try? Data(contentsOf: url), let tree = try? JSONValue(jsonData: data), let schema = tree["schema"]?.stringValue,
           SchemaVersion.compare(schema, expected: Lease.schemaIdentifier) == .updateRequired {
            return .updateRequired(.schema(schema))
        }
        return .unreadableLease(path: url.path)
    }

    static func read(_ url: URL) -> Lease? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? Lease.decode(from: data)
    }

    /// Reads this process's lease (a leftover of a reused pid is discarded), applies `body`, writes it
    /// back atomically, or deletes the file when both lists are empty.
    static func update(_ layout: StoreLayout, bundleId: String, _ body: (inout Lease) -> Void) throws {
        let pid = getpid()
        guard let start = ownStart else { throw StoreError.io(errno: errno, path: "proc_pidinfo(\(pid))") }
        let file = url(layout, pid: pid, bundleId: bundleId)
        var lease = Lease(pid: Int(pid), processStart: start, bundleId: bundleId)
        if let old = read(file), old.pid == Int(pid), old.processStart == start { lease = old }
        body(&lease)
        if lease.manifests.isEmpty && lease.installDigests.isEmpty {
            if unlink(file.path) != 0 && errno != ENOENT { throw StoreError.last(file.path) }
        } else {
            try BlobStore.makeDirectory(layout.leasesDir)
            try AtomicFile.write(try lease.canonicalData, to: file)
        }
    }

    static func remove(_ digests: [String], from list: inout [String]) {
        for d in digests {
            if let i = list.firstIndex(of: d) { list.remove(at: i) }
        }
    }
}

extension ModelStore {
    func addInstallDigests(_ digests: [String]) async throws {
        let id = bundleId
        try await lockedBlobs { layout in
            try LeaseFiles.update(layout, bundleId: id) { $0.installDigests.append(contentsOf: digests) }
        }
    }

    func removeInstallDigests(_ digests: [String]) async throws {
        let layout = self.layout, id = bundleId
        try await locked { try LeaseFiles.update(layout, bundleId: id) { LeaseFiles.remove(digests, from: &$0.installDigests) } }
    }

    /// This process's lease (nil when it has none). For tests and diagnostics.
    public func currentLease() -> Lease? {
        LeaseFiles.read(LeaseFiles.url(layout, pid: getpid(), bundleId: bundleId))
    }
}
