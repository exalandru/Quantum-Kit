import CryptoKit
import Darwin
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

    init(url: URL) throws {
        self.url = url
        fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        if fd < 0 { throw StoreError.last(url.path) }
    }

    deinit { if fd >= 0 { close(fd) } }

    public func append(_ data: Data) throws {
        guard fd >= 0 else { throw StoreError.io(errno: EBADF, path: url.path) }
        try AtomicFile.writeAll(fd, data, path: url.path)
        hasher.update(data: data)
        count += Int64(data.count)
    }

    /// Syncs and closes the file and returns its measured size and digest.
    public func finish() throws -> VerifiedFile {
        guard fd >= 0 else { throw StoreError.io(errno: EBADF, path: url.path) }
        defer { close(fd); fd = -1 }
        try AtomicFile.fullSync(fd, path: url.path)
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return VerifiedFile(url: url, bytes: count, sha256: digest)
    }

    /// Closes and deletes the partial file.
    public func abort() {
        if fd >= 0 { close(fd); fd = -1 }
        unlink(url.path)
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
