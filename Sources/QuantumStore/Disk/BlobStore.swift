import CryptoKit
import Darwin
import Dispatch
import Foundation

/// A file under `tmp/` whose size and SHA-256 were measured. Only `HashingWriter.finish()` and
/// `BlobStore.verify(file:…)` can create one outside the module.
public struct VerifiedFile: Sendable, Hashable {
    public let url: URL
    public let bytes: Int64
    public let sha256: String

    init(url: URL, bytes: Int64, sha256: String) {
        self.url = url; self.bytes = bytes; self.sha256 = sha256
    }
}

/// Writes a file under `tmp/` while hashing it incrementally.
public final class HashingWriter {
    public let url: URL
    private var fd: Int32
    private var hasher = SHA256()
    private var count: Int64 = 0
    /// Descriptor holding the `flock` of `<part>.lock` for resumable parts (-1 otherwise).
    private var lockFD: Int32 = -1
    /// Length of the prefix found on disk when a resumable part file was opened (0 for fresh files).
    public private(set) var resumeOffset: Int64 = 0

    init(url: URL) throws {
        self.url = url
        fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        if fd < 0 { throw StoreError.last(url.path) }
    }

    /// Adopts a part file already opened `O_RDWR` and `flock`ed by the caller: re-hashes the existing
    /// prefix and positions at its end. Takes ownership of `fd` (closed on failure).
    init(adopting fd: Int32, lockFD: Int32, url: URL) throws {
        self.url = url
        self.fd = fd
        self.lockFD = lockFD
        do {
            var buffer = [UInt8](repeating: 0, count: 1 << 20)
            var total: Int64 = 0
            while true {
                let n = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, off_t(total)) }
                if n < 0 {
                    if errno == EINTR { continue }
                    throw StoreError.last(url.path)
                }
                if n == 0 { break }
                buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[0..<n])) }
                total += Int64(n)
            }
            if lseek(fd, off_t(total), SEEK_SET) < 0 { throw StoreError.last(url.path) }
            count = total
            resumeOffset = total
        } catch {
            Darwin.close(fd)
            self.fd = -1
            releaseLock()
            throw error
        }
    }

    deinit {
        if fd >= 0 { Darwin.close(fd) }
        releaseLock()
    }

    private func releaseLock() {
        if lockFD >= 0 { _ = flock(lockFD, LOCK_UN); Darwin.close(lockFD); lockFD = -1 }
    }

    /// Bytes currently in the file (prefix + appended).
    public var bytesWritten: Int64 { count }

    public func append(_ data: Data) throws {
        guard fd >= 0 else { throw StoreError.io(errno: EBADF, path: url.path) }
        try AtomicFile.writeAll(fd, data, path: url.path)
        hasher.update(data: data)
        count += Int64(data.count)
    }

    /// Truncates the file to 0 and restarts the hash.
    public func reset() throws {
        guard fd >= 0 else { throw StoreError.io(errno: EBADF, path: url.path) }
        if ftruncate(fd, 0) != 0 || lseek(fd, 0, SEEK_SET) < 0 { throw StoreError.last(url.path) }
        hasher = SHA256()
        count = 0
        resumeOffset = 0
    }

    /// Syncs and closes the file and returns its measured size and digest.
    public func finish() throws -> VerifiedFile {
        guard fd >= 0 else { throw StoreError.io(errno: EBADF, path: url.path) }
        defer { Darwin.close(fd); fd = -1; releaseLock() }
        try AtomicFile.fullSync(fd, path: url.path)
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return VerifiedFile(url: url, bytes: count, sha256: digest)
    }

    /// Like `finish()` but keeps the descriptor (and its part-file lock) open until `close()`/`abort()`,
    /// so a concurrent downloader of the same blob cannot touch the file between verification and `put`.
    func finishKeepingLock() throws -> VerifiedFile {
        guard fd >= 0 else { throw StoreError.io(errno: EBADF, path: url.path) }
        try AtomicFile.fullSync(fd, path: url.path)
        let digest = { var copy = hasher; return copy.finalize() }().map { String(format: "%02x", $0) }.joined()
        return VerifiedFile(url: url, bytes: count, sha256: digest)
    }

    /// Closes the file (releasing its lock) and keeps it on disk, e.g. for a later resume.
    public func close() {
        if fd >= 0 { Darwin.close(fd); fd = -1 }
        releaseLock()
    }

    /// Closes and deletes the partial file.
    public func abort() {
        unlink(url.path)
        close()
    }
}

/// Content-addressed immutable blobs (`blobs/sha256/<hh>/<64hex>`, mode 0444).
public struct BlobStore: Sendable {
    public let layout: StoreLayout

    public init(layout: StoreLayout) { self.layout = layout }

    static func isValidDigest(_ s: String) -> Bool {
        s.utf8.count == 64 && s.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }

    public func url(for sha256: String) throws -> URL {
        guard Self.isValidDigest(sha256) else { throw StoreError.invalidDigest(sha256) }
        return layout.blobsDir
            .appendingPathComponent(String(sha256.prefix(2)), isDirectory: true)
            .appendingPathComponent(sha256)
    }

    public func contains(_ sha256: String) -> Bool {
        guard let u = try? url(for: sha256) else { return false }
        return FileManager.default.fileExists(atPath: u.path)
    }

    /// Creates a writer for a new file `tmp/<uuid>.part` (same volume as `blobs/`).
    public func makeWriter() throws -> HashingWriter {
        try Self.makeDirectory(layout.tmpDir)
        return try HashingWriter(url: layout.tmpDir.appendingPathComponent(UUID().uuidString + ".part"))
    }

    /// Opens or creates the resumable part file `tmp/<sha256>.part`, takes `flock(LOCK_EX)` on it (the
    /// blocking call runs off the cooperative pool; it serialises processes downloading the same blob),
    /// re-hashes the existing prefix and positions at its end (`resumeOffset`). The lock is held until
    /// the writer is finished, closed or aborted. Not cancellable while waiting for the lock.
    public func partWriter(for sha256: String) async throws -> HashingWriter {
        guard Self.isValidDigest(sha256) else { throw StoreError.invalidDigest(sha256) }
        try Self.makeDirectory(layout.tmpDir)
        let partURL = layout.tmpDir.appendingPathComponent(sha256 + ".part")
        let (fd, lockFD) = try await Self.openLockedPart(path: partURL.path)
        return try HashingWriter(adopting: fd, lockFD: lockFD, url: partURL)
    }

    /// Serialises downloaders of one blob through a dedicated lock file `<part>.lock` that is never
    /// chmod-ed, renamed or deleted (a lock on the part file itself breaks when `put` chmods it 0444
    /// and renames it). Once the lock is held, opens or creates the part. Returns (part fd, lock fd).
    private static func openLockedPart(path: String) async throws -> (Int32, Int32) {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Int32, Int32), Error>) in
            DispatchQueue.global(qos: .utility).async {
                let lockPath = path + ".lock"
                let lockFD = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
                if lockFD < 0 { cont.resume(throwing: StoreError.last(lockPath)); return }
                while flock(lockFD, LOCK_EX) != 0 {
                    if errno == EINTR { continue }
                    let e = StoreError.last(lockPath)
                    close(lockFD)
                    cont.resume(throwing: e)
                    return
                }
                let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
                if fd < 0 {
                    let e = StoreError.last(path)
                    close(lockFD)
                    cont.resume(throwing: e)
                    return
                }
                cont.resume(returning: (fd, lockFD))
            }
        }
    }

    /// Streams `file` (1 MiB chunks), measures size and SHA-256 and compares with the expectation.
    /// `file` MUST live directly in `tmp/` (same volume as `blobs/`, owned by the store): `put` renames
    /// it, so accepting any other path would move a caller's file. Does not delete `file` on mismatch.
    public func verify(file: URL, expectedBytes: Int64, expectedSHA256: String) throws -> VerifiedFile {
        guard file.standardizedFileURL.deletingLastPathComponent().path
                == layout.tmpDir.standardizedFileURL.path else {
            throw StoreError.io(errno: EXDEV, path: file.path)
        }
        let fd = open(file.path, O_RDONLY | O_CLOEXEC)
        if fd < 0 { throw StoreError.last(file.path) }
        defer { close(fd) }
        var hasher = SHA256()
        var total: Int64 = 0
        let chunk = 1 << 20
        var buffer = [UInt8](repeating: 0, count: chunk)
        while true {
            let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, chunk) }
            if n < 0 {
                if errno == EINTR { continue }
                throw StoreError.last(file.path)
            }
            if n == 0 { break }
            buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[0..<n])) }
            total += Int64(n)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard total == expectedBytes else {
            throw StoreError.integrity("size \(total) != expected \(expectedBytes) for \(file.lastPathComponent)")
        }
        guard digest == expectedSHA256 else {
            throw StoreError.integrity("sha256 \(digest) != expected \(expectedSHA256) for \(file.lastPathComponent)")
        }
        return VerifiedFile(url: file, bytes: total, sha256: digest)
    }

    /// Publishes a verified tmp file as a blob. Mismatch with the expectation deletes the tmp file and
    /// throws `StoreError.integrity`. An already present blob makes the tmp file redundant: deleted, success.
    public func put(_ file: VerifiedFile, expectedBytes: Int64, expectedSHA256: String) throws {
        guard Self.isValidDigest(expectedSHA256) else {
            unlink(file.url.path)
            throw StoreError.invalidDigest(expectedSHA256)
        }
        guard file.bytes == expectedBytes, file.sha256 == expectedSHA256 else {
            unlink(file.url.path)
            throw StoreError.integrity(
                "measured \(file.bytes) bytes / \(file.sha256), expected \(expectedBytes) / \(expectedSHA256)")
        }
        let dest = try url(for: expectedSHA256)
        if FileManager.default.fileExists(atPath: dest.path) {
            unlink(file.url.path)
            return
        }
        // Re-open to flush file content and make the mode immutable before it becomes visible.
        let fd = open(file.url.path, O_RDWR | O_CLOEXEC)
        if fd < 0 { throw StoreError.last(file.url.path) }
        do {
            try AtomicFile.fullSync(fd, path: file.url.path)
            if fchmod(fd, 0o444) != 0 { throw StoreError.last(file.url.path) }
            close(fd)
        } catch {
            close(fd)
            throw error
        }
        let dir = dest.deletingLastPathComponent()
        try Self.makeDirectory(dir)
        if rename(file.url.path, dest.path) != 0 { throw StoreError.last(dest.path) }
        try AtomicFile.syncDirectory(dir.path)
    }

    static func makeDirectory(_ url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch let e as NSError {
            throw StoreError.io(errno: Int32(e.code), path: url.path)
        }
    }
}
