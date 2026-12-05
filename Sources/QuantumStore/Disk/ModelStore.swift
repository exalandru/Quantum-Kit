import Foundation

/// Handle on the on-disk store. Mutations are serialised cross-process by `flock` on `store.lock`.
public actor ModelStore {
    public nonisolated let layout: StoreLayout
    public nonisolated let lock: FileLock
    public nonisolated let blobs: BlobStore
    /// Names this process's lease file (`leases/<pid>-<bundleId>.json`).
    public nonisolated let bundleId: String
    private var opened = false

    public init(layout: StoreLayout, bundleId: String = Bundle.main.bundleIdentifier ?? "unknown") {
        self.layout = layout
        self.bundleId = bundleId
        self.lock = FileLock(url: layout.lockFile)
        self.blobs = BlobStore(layout: layout)
    }

    /// Creates directories, `store.json` and `installs.json` if absent and removes stale
    /// `*.tmp-*` metadata siblings, under the lock. Idempotent.
    public func open() async throws {
        if opened { return }
        for dir in [layout.root, layout.manifestsDir, layout.leasesDir, layout.blobsDir, layout.tmpDir] {
            try BlobStore.makeDirectory(dir)
        }
        let layout = self.layout
        try await lock.withExclusiveLock {
            AtomicFile.removeStaleTemporaries(in: layout.root)
            if let e = FileManager.default.enumerator(at: layout.manifestsDir, includingPropertiesForKeys: [.isDirectoryKey]) {
                var dirs = [layout.manifestsDir]
                for case let u as URL in e where (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    dirs.append(u)
                }
                for d in dirs { AtomicFile.removeStaleTemporaries(in: d) }
            }
            let fm = FileManager.default
            if !fm.fileExists(atPath: layout.storeJSON.path) {
                let info = StoreInfo(createdAt: ISO8601DateFormatter().string(from: Date()))
                try AtomicFile.write(try info.canonicalData, to: layout.storeJSON)
            }
            if !fm.fileExists(atPath: layout.installsJSON.path) {
                let empty = Installs(requirements: [], installed: [])
                try AtomicFile.write(try empty.canonicalData, to: layout.installsJSON)
            }
        }
        opened = true
    }

    /// Reads `installs.json` without taking the lock (writers replace it atomically).
    public func installs() async throws -> Installs {
        try Self.readInstalls(layout.installsJSON)
    }

    /// lock → read `installs.json` → `body` → canonical encode → atomic write → unlock.
    public func mutateInstalls<T>(_ body: (inout Installs) throws -> T) async throws -> T {
        try await open()
        let url = layout.installsJSON
        return try await lock.withExclusiveLock {
            var installs = try Self.readInstalls(url)
            let result = try body(&installs)
            try AtomicFile.write(try installs.canonicalData, to: url)
            return result
        }
    }

    /// open → lock → `body` (synchronous, runs while the store lock is held).
    func locked<T>(_ body: () throws -> T) async throws -> T {
        try await open()
        return try await lock.withExclusiveLock(body)
    }

    static func readInstalls(_ url: URL) throws -> Installs {
        let data: Data
        do { data = try Data(contentsOf: url) } catch let e as NSError {
            throw StoreError.io(errno: e.domain == NSPOSIXErrorDomain ? Int32(e.code) : ENOENT, path: url.path)
        }
        do { return try Installs.decode(from: data) } catch { throw StoreError.corrupt(path: url.path) }
    }

    /// Removes the requirement of `app` for (modelId, variant). Does not run GC.
    public func removeRequirement(app: String, modelId: String, variant: Variant) async throws {
        try await mutateInstalls { installs in
            installs.requirements.removeAll { $0.app == app && $0.modelId == modelId && $0.variant == variant }
        }
    }

    /// Removes every requirement of `app`. Does not run GC.
    public func removeRequirements(app: String) async throws {
        try await mutateInstalls { installs in installs.requirements.removeAll { $0.app == app } }
    }
}
