import Darwin
import Foundation

public struct GCReport: Sendable, Equatable {
    /// `<modelId>/<variant>/<release>.json` of every deleted manifest file (non-live and orphans).
    public var removedManifests: [String] = []
    /// Digests of deleted blobs.
    public var removedBlobs: [String] = []
    public var removedBlobBytes: Int64 = 0
    /// Names of deleted `tmp/*.part` files.
    public var removedParts: [String] = []
    /// Names of deleted (dead or unreadable) lease files.
    public var removedLeases: [String] = []
    public var removedBlobCount: Int { removedBlobs.count }
}

extension ModelStore {
    /// Garbage collection under the store lock (spec §5.3).
    public func collectGarbage() async throws -> GCReport { try await collectGarbage(now: Date()) }

    /// `now` is injectable for the 24 h rule of `tmp/*.part`.
    func collectGarbage(now: Date) async throws -> GCReport {
        let report = try await lockedBlobs { layout in try Self.collectLocked(layout: layout, now: now) }
        StoreChanges.post(root: rootLayout.root)
        return report
    }

    static let partMaxAge: TimeInterval = 24 * 3600

    private static func listing(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
    }

    private static func digests(of manifest: ModelManifest) -> [String] { manifest.allFileRecords.map(\.sha256) }

    private static func collectLocked(layout: StoreLayout, now: Date) throws -> GCReport {
        var report = GCReport()
        var installs = try readInstalls(layout.installsJSON)

        // Leases: live ones protect manifests and in-flight blobs; the others are deleted.
        var leasedManifests = Set<String>(), leasedDigests = Set<String>()
        var deadLeases: [URL] = []
        for name in listing(layout.leasesDir) where name.hasSuffix(".json") {
            let url = layout.leasesDir.appendingPathComponent(name)
            if let lease = LeaseFiles.read(url) {
                if LeaseFiles.isLive(lease) {
                    leasedManifests.formUnion(lease.manifests)
                    leasedDigests.formUnion(lease.installDigests)
                } else {
                    deadLeases.append(url)
                }
            } else if let pid = LeaseFiles.pid(fromFileName: name), LeaseFiles.pidExists(pid) {
                // Unreadable lease of a running process (e.g. a newer lease schema written by a newer
                // app): what it protects is unknown, so GC must not delete anything (fail closed).
                throw StoreError.unreadableLease(path: url.path)
            } else {
                deadLeases.append(url)
            }
        }

        // Live manifests: the highest installed release ≥ minRelease of each requirement, or leased.
        var live = leasedManifests
        for req in installs.requirements {
            let top = installs.installed
                .filter { $0.modelId == req.modelId && $0.variant == req.variant && $0.release >= req.minRelease }
                .max { $0.release < $1.release }
            if let top { live.insert(top.manifestSha256) }
        }
        let kept = installs.installed.filter { live.contains($0.manifestSha256) }
        let dropped = installs.installed.filter { !live.contains($0.manifestSha256) }

        // Plan first: the digests of every kept manifest (an unreadable one aborts before any deletion).
        var referenced = leasedDigests
        for e in kept {
            let url = layout.manifestURL(modelId: e.modelId, variant: e.variant, release: e.release)
            guard let bytes = try? Data(contentsOf: url), CanonicalJSON.sha256Hex(bytes) == e.manifestSha256,
                  let m = try? ModelManifest.decode(from: bytes)
            else { throw StoreError.corrupt(path: url.path) }
            referenced.formUnion(digests(of: m))
        }

        // 1. installs.json first, then the manifest files (a crash leaves orphans, never dangling entries).
        if !dropped.isEmpty {
            installs.installed = kept
            try AtomicFile.write(try installs.canonicalData, to: layout.installsJSON)
        }
        for e in dropped {
            let url = layout.manifestURL(modelId: e.modelId, variant: e.variant, release: e.release)
            if unlink(url.path) != 0 && errno != ENOENT { throw StoreError.last(url.path) }
            report.removedManifests.append("\(e.modelId)/\(e.variant.rawValue)/\(e.release).json")
        }
        // Orphans: manifest files without an `installed` entry.
        let keptPaths = Set(kept.map { layout.manifestURL(modelId: $0.modelId, variant: $0.variant, release: $0.release).path })
        for model in listing(layout.manifestsDir) {
            let modelDir = layout.manifestsDir.appendingPathComponent(model, isDirectory: true)
            for variant in listing(modelDir) {
                let variantDir = modelDir.appendingPathComponent(variant, isDirectory: true)
                for file in listing(variantDir) where file.hasSuffix(".json") {
                    let url = variantDir.appendingPathComponent(file)
                    if keptPaths.contains(url.path) { continue }
                    if unlink(url.path) != 0 && errno != ENOENT { throw StoreError.last(url.path) }
                    report.removedManifests.append("\(model)/\(variant)/\(file)")
                }
            }
        }

        // 2. Blobs referenced by nothing.
        for hh in listing(layout.blobsDir) {
            let dir = layout.blobsDir.appendingPathComponent(hh, isDirectory: true)
            for name in listing(dir) where BlobStore.isValidDigest(name) && !referenced.contains(name) {
                let url = dir.appendingPathComponent(name)
                var st = stat()
                let size: Int64 = stat(url.path, &st) == 0 ? Int64(st.st_size) : 0
                if unlink(url.path) != 0 && errno != ENOENT { throw StoreError.last(url.path) }
                report.removedBlobs.append(name)
                report.removedBlobBytes += size
            }
        }

        // 3. Dead leases.
        for url in deadLeases {
            if unlink(url.path) == 0 { report.removedLeases.append(url.lastPathComponent) }
        }

        // 4. Old parts whose `<part>.lock` is free. Lock files are never deleted.
        for name in listing(layout.tmpDir) where name.hasSuffix(".part") {
            let part = layout.tmpDir.appendingPathComponent(name)
            var st = stat()
            guard stat(part.path, &st) == 0 else { continue }
            let mtime = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec)
                             + TimeInterval(st.st_mtimespec.tv_nsec) / 1e9)
            guard now.timeIntervalSince(mtime) > partMaxAge else { continue }
            let lockFD = Darwin.open(part.path + ".lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
            if lockFD < 0 { continue }
            defer { close(lockFD) }
            guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { continue }
            if unlink(part.path) == 0 { report.removedParts.append(name) }
            _ = flock(lockFD, LOCK_UN)
        }
        return report
    }
}
