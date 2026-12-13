import CryptoKit
import Darwin
import Foundation

public struct VerifyReport: Sendable, Equatable {
    public var checkedBlobs = 0
    /// Digests of blobs whose content did not match their name (deleted).
    public var corruptBlobs: [String] = []
    /// `<modelId>/<variant>/<release>.json` of manifests removed because they reference a corrupt blob.
    public var removedManifests: [String] = []
}

extension ModelStore {
    private struct Identity: Equatable { var dev: Int32; var ino: UInt64; var size: Int64; var sec: Int; var nsec: Int }

    /// Re-hashes every blob without holding the lock, then removes mismatching blobs and every manifest
    /// referencing them under the lock (spec §5.5). Requirements are kept.
    public func verify() async throws -> VerifyReport {
        try await requireOnline()
        let layout = self.layout
        var report = VerifyReport()
        var bad: [(digest: String, identity: Identity)] = []
        let fm = FileManager.default
        for hh in ((try? fm.contentsOfDirectory(atPath: layout.blobsDir.path)) ?? []).sorted() {
            let dir = layout.blobsDir.appendingPathComponent(hh, isDirectory: true)
            for name in ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).sorted() where BlobStore.isValidDigest(name) {
                let path = dir.appendingPathComponent(name).path
                guard let (digest, id) = try Self.hashFile(path) else { continue }  // vanished (GC)
                report.checkedBlobs += 1
                if digest != name { bad.append((name, id)) }
            }
        }
        guard !bad.isEmpty else { return report }
        return try await lockedBlobs { layout in
            let blobs = BlobStore(layout: layout)
            let document = try InstallsDocument.read(layout.installsJSON)
            var installs = document.installs
            var corrupt = Set<String>()
            for b in bad {
                let path = try blobs.url(for: b.digest).path
                var st = stat()
                // Skip a blob that was replaced since it was hashed (e.g. re-installed after a GC).
                guard stat(path, &st) == 0, Self.identity(st) == b.identity else { continue }
                if unlink(path) != 0 && errno != ENOENT { throw StoreError.last(path) }
                corrupt.insert(b.digest)
                report.corruptBlobs.append(b.digest)
            }
            var keep: [InstalledModel] = []
            for e in installs.installed {
                let url = layout.manifestURL(modelId: e.modelId, variant: e.variant, release: e.release)
                if let bytes = try? Data(contentsOf: url), let m = try? ModelManifest.decode(from: bytes),
                   m.allFileRecords.contains(where: { corrupt.contains($0.sha256) }) {
                    if unlink(url.path) != 0 && errno != ENOENT { throw StoreError.last(url.path) }
                    report.removedManifests.append("\(e.modelId)/\(e.variant.rawValue)/\(e.release).json")
                } else {
                    keep.append(e)
                }
            }
            if keep.count != installs.installed.count {
                installs.installed = keep
                try AtomicFile.write(try document.encoded(installs), to: layout.installsJSON)
            }
            return report
        }
    }

    private static func identity(_ st: stat) -> Identity {
        Identity(dev: st.st_dev, ino: st.st_ino, size: Int64(st.st_size),
                 sec: st.st_mtimespec.tv_sec, nsec: st.st_mtimespec.tv_nsec)
    }

    /// Streams the file in 1 MiB chunks. nil when the file does not exist any more.
    private static func hashFile(_ path: String) throws -> (String, Identity)? {
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw StoreError.last(path)
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw StoreError.last(path) }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n < 0 {
                if errno == EINTR { continue }
                throw StoreError.last(path)
            }
            if n == 0 { break }
            buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[0..<n])) }
        }
        return (hasher.finalize().map { String(format: "%02x", $0) }.joined(), identity(st))
    }
}
