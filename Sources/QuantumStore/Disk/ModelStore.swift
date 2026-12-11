import Foundation

import os

/// Handle on the on-disk store. Mutations are serialised cross-process by `flock` on `store.lock`.
///
/// `layout.blobRoot` is the blob root resolved at `open()` from `store.json` (relocated blobs, spec §4.3);
/// before `open()` it is the seed given to `init`. While the blob root is unreachable the store is
/// offline: metadata stays readable, every blob operation throws `StoreError.storeOffline`.
public actor ModelStore {
    public nonisolated let lock: FileLock
    /// Names this process's lease file (`leases/<pid>-<bundleId>.json`).
    public nonisolated let bundleId: String
    /// Layout with `blobRoot == root`: where metadata and the lock live.
    nonisolated let rootLayout: StoreLayout
    nonisolated let blobState: OSAllocatedUnfairLock<BlobRootState>
    private var opened = false

    /// Current layout (the blob root as of the last resolution).
    public nonisolated var layout: StoreLayout { blobState.withLock { $0.layout } }
    /// Blob store over the current blob root.
    public nonisolated var blobs: BlobStore { BlobStore(layout: layout) }

    public init(layout: StoreLayout, bundleId: String = Bundle.main.bundleIdentifier ?? "unknown") {
        self.rootLayout = StoreLayout(root: layout.root)
        self.blobState = OSAllocatedUnfairLock(initialState: BlobRootState(layout: layout))
        self.bundleId = bundleId
        self.lock = FileLock(url: layout.lockFile)
    }

    deinit {
        blobState.withLock { $0.scoped?.stopAccessingSecurityScopedResource() }
    }

    /// Creates directories, `store.json` and `installs.json` if absent, removes stale `*.tmp-*` metadata
    /// siblings, resolves the blob root and finishes a pending blob-relocation cleanup, under the lock.
    /// Succeeds for metadata even when the blob root is offline. Idempotent.
    public func open() async throws {
        if opened { return }
        let layout = rootLayout
        for dir in [layout.root, layout.manifestsDir, layout.leasesDir, layout.downloadsDir] { try BlobStore.makeDirectory(dir) }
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
            try self.syncBlobRootLocked()
        }
        opened = true
    }

    /// open → lock → re-resolve the blob root (another process may have relocated it) → throws
    /// `storeOffline` if unreachable → `body` with the current layout.
    func lockedBlobs<T>(_ body: (StoreLayout) throws -> T) async throws -> T {
        try await open()
        return try await lock.withExclusiveLock {
            try self.syncBlobRootLocked()
            if let volume = self.blobState.withLock({ $0.offlineVolume }) { throw StoreError.storeOffline(volume: volume) }
            return try body(self.layout)
        }
    }

    /// Throws `storeOffline` unless the blob root is reachable.
    func requireOnline() async throws { try await lockedBlobs { _ in () } }

    /// Reads `installs.json` without taking the lock (writers replace it atomically).
    public func installs() async throws -> Installs {
        try Self.readInstalls(layout.installsJSON)
    }

    /// lock → read `installs.json` → `body` → canonical encode → atomic write → unlock.
    public func mutateInstalls<T>(_ body: (inout Installs) throws -> T) async throws -> T {
        try await open()
        let url = layout.installsJSON
        let result = try await lock.withExclusiveLock {
            var installs = try Self.readInstalls(url)
            let result = try body(&installs)
            try AtomicFile.write(try installs.canonicalData, to: url)
            return result
        }
        StoreChanges.post(root: rootLayout.root)  // after the lock is released: readers reload at once (spec §4.4)
        return result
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
