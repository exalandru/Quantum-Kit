import Darwin
import Foundation

/// Atomic replacement of a metadata file: write `<url>.tmp-<uuid>` in the same directory, full fsync,
/// `rename` over `url`, fsync the directory. Readers never observe a partial file.
public enum AtomicFile {
    /// Infix that marks temporary siblings (`installs.json.tmp-<uuid>`).
    static let tmpMarker = ".tmp-"

    public static func write(_ data: Data, to url: URL) throws {
        let path = url.path
        let dir = url.deletingLastPathComponent().path
        let tmpPath = path + tmpMarker + UUID().uuidString
        let fd = open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        if fd < 0 { throw StoreError.last(tmpPath) }
        do {
            try writeAll(fd, data, path: tmpPath)
            try fullSync(fd, path: tmpPath)
            close(fd)
        } catch {
            close(fd)
            unlink(tmpPath)
            throw error
        }
        TestHooks.hangBeforeRenameIfRequested()
        if rename(tmpPath, path) != 0 {
            let e = StoreError.last(path)
            unlink(tmpPath)
            throw e
        }
        try syncDirectory(dir)
    }

    static func writeAll(_ fd: Int32, _ data: Data, path: String) throws {
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw StoreError.last(path)
                }
                offset += n
            }
        }
    }

    static func fullSync(_ fd: Int32, path: String) throws {
        if fcntl(fd, F_FULLFSYNC) != 0 { throw StoreError.last(path) }
    }

    static func syncDirectory(_ dir: String) throws {
        let dfd = open(dir, O_RDONLY | O_CLOEXEC)
        if dfd < 0 { throw StoreError.last(dir) }
        defer { close(dfd) }
        if fsync(dfd) != 0 { throw StoreError.last(dir) }
    }

    /// Removes `<name>.json.tmp-<uuid>` files directly in `directory` (non-recursive), the exact shape `write` leaves behind
    /// when the process dies between the temporary write and the rename. Stricter than `removeStaleTemporaries`: a record or
    /// lease file whose own name contains `.tmp-` is never touched. Returns the removed paths.
    @discardableResult
    static func removeStaleAtomicTemporaries(in directory: URL) -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        var removed: [String] = []
        for name in names {
            guard let r = name.range(of: ".json" + tmpMarker, options: .backwards),
                  r.upperBound < name.endIndex, UUID(uuidString: String(name[r.upperBound...])) != nil else { continue }
            let p = directory.appendingPathComponent(name).path
            if unlink(p) == 0 { removed.append(p) }
        }
        return removed
    }

    /// Removes `*.tmp-*` files directly in `directory` (non-recursive). Returns the removed paths.
    @discardableResult
    static func removeStaleTemporaries(in directory: URL) -> [String] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return [] }
        var removed: [String] = []
        for name in names where name.contains(tmpMarker) {
            let p = directory.appendingPathComponent(name).path
            if unlink(p) == 0 { removed.append(p) }
        }
        return removed
    }
}

/// Test-only hook, enabled solely by the environment variable below.
enum TestHooks {
    static let hangEnv = "QUANTUM_STORE_TEST_HANG_BEFORE_RENAME"
    static let crashAfterRelocationCommitEnv = "QUANTUM_STORE_TEST_CRASH_AFTER_COMMIT"

    /// Terminates the process right after the relocation commit write (crash witness).
    static func crashAfterRelocationCommitIfRequested() {
        guard getenv(crashAfterRelocationCommitEnv).map({ String(cString: $0) }) == "1" else { return }
        _exit(9)
    }

    static func hangBeforeRenameIfRequested() {
        guard getenv(hangEnv).map({ String(cString: $0) }) == "1" else { return }
        fputs("READY\n", stdout)
        fflush(stdout)
        while true { pause() }
    }
}
