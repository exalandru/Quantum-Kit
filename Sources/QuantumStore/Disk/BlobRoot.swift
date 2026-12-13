import CryptoKit
import Darwin
import Foundation
import os

/// Mutable, lock-protected part of `ModelStore`: where the blobs currently live (spec §4.3).
struct BlobRootState: Sendable {
    var layout: StoreLayout
    /// The `store.json.blobRootBookmark` string `layout.blobRoot` was resolved from.
    var bookmark: String?
    var resolved = false
    /// Last known volume name while the blob root is unreachable; nil when online.
    var offlineVolume: String?
    /// Security-scoped URL kept open for the store's lifetime (sandboxed processes only).
    var scoped: URL?

    init(layout: StoreLayout) { self.layout = layout }
}

enum BlobRootBookmarks {
    /// `.withSecurityScope` only when the process is sandboxed (spec D-d).
    static var sandboxed: Bool { ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil }

    static func create(for url: URL) throws -> String {
        let options: URL.BookmarkCreationOptions = sandboxed ? [.withSecurityScope] : []
        do {
            return try url.bookmarkData(options: options, includingResourceValuesForKeys: [.volumeNameKey],
                                        relativeTo: nil).base64EncodedString()
        } catch let e as NSError {
            throw StoreError.io(errno: e.domain == NSPOSIXErrorDomain ? Int32(e.code) : EIO, path: url.path)
        }
    }

    struct Resolution {
        var url: URL
        var stale: Bool
    }

    static func resolve(_ base64: String) -> Resolution? {
        guard let data = Data(base64Encoded: base64) else { return nil }
        var options: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting]
        if sandboxed { options.insert(.withSecurityScope) }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: options, relativeTo: nil,
                                 bookmarkDataIsStale: &stale) else { return nil }
        return Resolution(url: url, stale: stale)
    }

    static func volumeName(_ base64: String) -> String? {
        guard let data = Data(base64Encoded: base64) else { return nil }
        return URL.resourceValues(forKeys: [.volumeNameKey], fromBookmarkData: data)?.volumeName
    }
}

extension ModelStore {
    // MARK: store.json

    nonisolated func readInfoLocked() throws -> StoreInfo {
        let url = rootLayout.storeJSON
        let data: Data
        do { data = try Data(contentsOf: url) } catch let e as NSError {
            throw StoreError.io(errno: e.domain == NSPOSIXErrorDomain ? Int32(e.code) : ENOENT, path: url.path)
        }
        do { return try StoreInfo.decode(from: data) } catch let e as StoreError { throw e } catch { throw StoreError.corrupt(path: url.path) }
    }

    /// Writes `store.json` from `info`, keeping every field of the file on disk that this client does not own (a newer
    /// client's `minClient`, a future flag): `info` replaces the fields `StoreInfo` has, and removes the ones it dropped.
    nonisolated func writeInfoLocked(_ info: StoreInfo) throws {
        let url = rootLayout.storeJSON
        let owned = try Self.ownedFields(info)
        var object: [String: JSONValue] = [:]
        if let data = try? Data(contentsOf: url), let tree = try? JSONValue(jsonData: data), case .object(let raw) = tree {
            object = raw
            if let before = try? StoreInfo(jsonValue: tree) {
                for name in try Self.ownedFields(before).keys where owned[name] == nil { object[name] = nil }
            }
        }
        for (name, value) in owned { object[name] = value }
        try AtomicFile.write(CanonicalJSON.encode(.object(object)), to: url)
    }

    private nonisolated static func ownedFields(_ info: StoreInfo) throws -> [String: JSONValue] {
        guard case .object(let o) = try JSONValue(jsonData: JSONEncoder().encode(info)) else { return [:] }
        return o
    }

    // MARK: Resolution (call with the store lock held)

    /// Brings the in-memory blob root in line with `store.json`: resolves the bookmark (again when it
    /// changed or the store was offline), re-creates a stale bookmark, finishes a pending relocation
    /// cleanup and creates `blobs/` and `tmp/` when online. Unresolvable or missing → offline state.
    nonisolated func syncBlobRootLocked() throws {
        var info = try readInfoLocked()
        let snapshot = blobState.withLock { $0 }
        let root = rootLayout.root
        if snapshot.resolved && snapshot.offlineVolume == nil && snapshot.bookmark == info.blobRootBookmark
            && info.oldBlobRootBookmark == nil { return }

        var blobRoot = root
        var offline: String?
        var scoped = snapshot.scoped
        if let bookmark = info.blobRootBookmark {
            if let r = BlobRootBookmarks.resolve(bookmark), Self.isDirectory(r.url) {
                blobRoot = r.url
                if r.stale {
                    info.blobRootBookmark = try BlobRootBookmarks.create(for: r.url)
                    try writeInfoLocked(info)
                }
                if BlobRootBookmarks.sandboxed, snapshot.scoped?.path != r.url.path {
                    snapshot.scoped?.stopAccessingSecurityScopedResource()
                    scoped = r.url.startAccessingSecurityScopedResource() ? r.url : nil
                }
            } else {
                offline = BlobRootBookmarks.volumeName(bookmark) ?? "unknown"
            }
        }
        let (finalRoot, finalBookmark, finalOffline, finalScoped) = (blobRoot, info.blobRootBookmark, offline, scoped)
        blobState.withLock {
            $0.layout = StoreLayout(root: root, blobRoot: finalRoot)
            $0.bookmark = finalBookmark
            $0.resolved = true
            $0.offlineVolume = finalOffline
            $0.scoped = finalScoped
        }
        guard offline == nil else { return }

        if info.oldBlobRootBookmark != nil { try finishRelocationCleanupLocked(&info, currentBlobRoot: blobRoot) }
        let layout = self.layout
        for dir in [layout.blobsDir, layout.tmpDir] { try BlobStore.makeDirectory(dir) }
    }

    nonisolated static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    static func samePath(_ a: URL, _ b: URL) -> Bool {
        a.resolvingSymlinksInPath().standardizedFileURL.path == b.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Deletes `blobs/` and `tmp/` of the previous location named by `oldBlobRootBookmark`, then rewrites
    /// `store.json` without it. If the old location cannot be resolved the record stays for a later open.
    nonisolated func finishRelocationCleanupLocked(_ info: inout StoreInfo, currentBlobRoot: URL) throws {
        guard let old = info.oldBlobRootBookmark else { return }
        let oldURL: URL
        if old == "root" {
            oldURL = rootLayout.root
        } else if let r = BlobRootBookmarks.resolve(old), Self.isDirectory(r.url) {
            oldURL = r.url
        } else {
            return
        }
        if !Self.samePath(oldURL, currentBlobRoot) {
            for name in ["blobs", "tmp"] {
                try Self.removeTree(oldURL.appendingPathComponent(name, isDirectory: true))
            }
        }
        info.oldBlobRootBookmark = nil
        try writeInfoLocked(info)
    }

    /// Recursively deletes `url` (directories made user-writable first; 0444 blobs are unlinked).
    static func removeTree(_ url: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        var dirs = [url]
        if let e = fm.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey]) {
            for case let u as URL in e where (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                dirs.append(u)
            }
        }
        for d in dirs {
            var st = stat()
            if stat(d.path, &st) == 0 { _ = chmod(d.path, st.st_mode | S_IRWXU) }
        }
        do { try fm.removeItem(at: url) } catch let e as NSError {
            throw StoreError.io(errno: e.domain == NSPOSIXErrorDomain ? Int32(e.code) : EIO, path: url.path)
        }
    }

    // MARK: Relocation (spec §4.3)

    /// Moves every blob (and `tmp/`) to `newBlobRoot` — or back to the store root when `newBlobRoot` is the
    /// store root. Refuses with `busy` while a live process has an install in progress or holds a
    /// resolved model.
    public func relocateBlobs(to newBlobRoot: URL) async throws {
        try await lockedBlobs { layout in try self.relocateLocked(from: layout, to: newBlobRoot) }
        StoreChanges.post(root: rootLayout.root)
    }

    private func relocateLocked(from current: StoreLayout, to target: URL) throws {
        if Self.samePath(current.blobRoot, target) { return }
        try Self.refuseIfInstallInProgress(rootLayout)
        let toRoot = Self.samePath(rootLayout.root, target)
        try BlobStore.makeDirectory(target)

        let newBlobs = StoreLayout(root: rootLayout.root, blobRoot: target)
        let fm = FileManager.default
        let blobsExisted = fm.fileExists(atPath: newBlobs.blobsDir.deletingLastPathComponent().path)
        let tmpExisted = fm.fileExists(atPath: newBlobs.tmpDir.path)
        var created: [URL] = []
        var info = try readInfoLocked()
        do {
            try BlobStore.makeDirectory(newBlobs.tmpDir)
            try BlobStore.makeDirectory(newBlobs.blobsDir)
            for hh in ((try? fm.contentsOfDirectory(atPath: current.blobsDir.path)) ?? []).sorted() {
                let dir = current.blobsDir.appendingPathComponent(hh, isDirectory: true)
                for name in ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
                where BlobStore.isValidDigest(name) {
                    if let made = try Self.copyBlob(from: dir.appendingPathComponent(name), digest: name, to: newBlobs) {
                        created.append(made)
                    }
                }
            }
            info.oldBlobRootBookmark = info.blobRootBookmark ?? "root"
            info.blobRootBookmark = toRoot ? nil : try BlobRootBookmarks.create(for: target)
            try writeInfoLocked(info)  // commit point
        } catch {
            // Before the commit: remove what this attempt created; the old location is untouched.
            if blobsExisted {
                for u in created { unlink(u.path) }
            } else {
                try? Self.removeTree(newBlobs.blobsDir.deletingLastPathComponent())
            }
            if !tmpExisted { try? Self.removeTree(newBlobs.tmpDir) }
            throw error
        }
        TestHooks.crashAfterRelocationCommitIfRequested()
        // Same path as a later Darwin.open(): resolve the new root, delete the old blobs/ and tmp/.
        try syncBlobRootLocked()
    }

    private static func refuseIfInstallInProgress(_ layout: StoreLayout) throws {
        let fm = FileManager.default
        for name in ((try? fm.contentsOfDirectory(atPath: layout.leasesDir.path)) ?? []).sorted() where name.hasSuffix(".json") {
            let url = layout.leasesDir.appendingPathComponent(name)
            if let lease = LeaseFiles.read(url) {
                // Any live use blocks: an install in flight, or a resolved model whose blob URLs a running
                // app may still open lazily (shards) — deleting the old blobs would break it.
                if LeaseFiles.isLive(lease) && (!lease.installDigests.isEmpty || !lease.manifests.isEmpty) {
                    throw StoreError.busy
                }
            } else if let pid = LeaseFiles.pid(fromFileName: name), LeaseFiles.pidExists(pid) {
                throw LeaseFiles.unreadableError(url)
            }
        }
    }

    /// Copies one blob via `<new>/tmp`, verifies size and SHA-256 of the copy, makes it 0444 and renames it
    /// into place. An already present, intact copy is kept (returns nil); a damaged one is replaced.
    private static func copyBlob(from src: URL, digest: String, to dst: StoreLayout) throws -> URL? {
        let dest = try BlobStore(layout: dst).url(for: digest)
        let fm = FileManager.default
        if fm.fileExists(atPath: dest.path) {
            if let (d, _) = try? hashFile(dest.path), d == digest { return nil }
            if unlink(dest.path) != 0 && errno != ENOENT { throw StoreError.last(dest.path) }
        }
        let rfd = Darwin.open(src.path, O_RDONLY | O_CLOEXEC)
        if rfd < 0 { throw StoreError.last(src.path) }
        defer { Darwin.close(rfd) }
        var st = stat()
        guard fstat(rfd, &st) == 0 else { throw StoreError.last(src.path) }

        let tmp = dst.tmpDir.appendingPathComponent(UUID().uuidString + ".part")
        let wfd = Darwin.open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        if wfd < 0 { throw StoreError.last(tmp.path) }
        do {
            var buffer = [UInt8](repeating: 0, count: 1 << 20)
            var total: Int64 = 0
            while true {
                let n = buffer.withUnsafeMutableBytes { Darwin.read(rfd, $0.baseAddress, $0.count) }
                if n < 0 {
                    if errno == EINTR { continue }
                    throw StoreError.last(src.path)
                }
                if n == 0 { break }
                try AtomicFile.writeAll(wfd, Data(buffer[0..<n]), path: tmp.path)
                total += Int64(n)
            }
            try AtomicFile.fullSync(wfd, path: tmp.path)
            guard fchmod(wfd, 0o444) == 0 else { throw StoreError.last(tmp.path) }
            Darwin.close(wfd)
            // Verify the copy as written, not the stream that produced it.
            let (copyDigest, copySize) = try hashFile(tmp.path)
            guard copySize == total, copySize == Int64(st.st_size) else {
                throw StoreError.integrity("copy of \(digest): size \(copySize) != source \(st.st_size)")
            }
            guard copyDigest == digest else {
                throw StoreError.integrity("copy of \(digest): sha256 \(copyDigest)")
            }
            let dir = dest.deletingLastPathComponent()
            try BlobStore.makeDirectory(dir)
            if rename(tmp.path, dest.path) != 0 { throw StoreError.last(dest.path) }
            try AtomicFile.syncDirectory(dir.path)
            return dest
        } catch {
            Darwin.close(wfd)  // harmless EBADF when already closed
            unlink(tmp.path)
            throw error
        }
    }

    private static func hashFile(_ path: String) throws -> (String, Int64) {
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        if fd < 0 { throw StoreError.last(path) }
        defer { Darwin.close(fd) }
        var hasher = SHA256()
        var total: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n < 0 {
                if errno == EINTR { continue }
                throw StoreError.last(path)
            }
            if n == 0 { break }
            buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[0..<n])) }
            total += Int64(n)
        }
        return (hasher.finalize().map { String(format: "%02x", $0) }.joined(), total)
    }
}
