import Darwin
import Foundation

/// What the UI shows when a click-through license must be accepted before any download.
public struct LicensePrompt: Sendable, Hashable {
    public let modelId: String
    public let displayName: String
    public let variant: Variant
    public let license: License
}

/// Byte-level progress of an install (`bytesTotal` counts every distinct blob of the manifest).
public struct InstallProgress: Sendable, Hashable {
    public let modelId: String
    public let variant: Variant
    /// Logical path of the file being downloaded.
    public let path: String
    public let bytesDone: Int64
    public let bytesTotal: Int64
}

private struct PlannedFile {
    let path: String
    let remote: String
    let bytes: Int64
    let sha256: String
}

extension ModelStore {
    /// Installs `variant` of `entry` for `app` (spec §5.1). See the order documented in the S3 brief.
    public func install(
        entry: CatalogueEntry,
        variant: Variant,
        app: String,
        minRelease: Int,
        transport: any BlobTransport,
        acceptLicense: @Sendable (LicensePrompt) async -> Bool,
        progress: (@Sendable (InstallProgress) -> Void)? = nil
    ) async throws -> InstalledModel {
        guard entry.origin != .localConversion else { throw StoreError.notInstallable(entry.origin) }
        guard let ref = entry.variants[variant.rawValue]?.manifest else { throw StoreError.noManifest(variant) }
        try await requireOnline()

        // 1. Manifest.
        let manifestURL = try HuggingFaceURL.resolve(manifest: ref)
        let manifestBytes = try await Self.fetchWhole(manifestURL, limit: ref.bytes, transport: transport)
        guard Int64(manifestBytes.count) == ref.bytes else {
            throw StoreError.integrity("manifest size \(manifestBytes.count) != expected \(ref.bytes)")
        }
        let digest = CanonicalJSON.sha256Hex(manifestBytes)
        guard digest == ref.sha256 else {
            throw StoreError.integrity("manifest sha256 \(digest) != expected \(ref.sha256)")
        }
        let tree: JSONValue
        do { tree = try JSONValue(jsonData: manifestBytes) } catch { throw StoreError.notCanonical }
        guard CanonicalJSON.encode(tree) == manifestBytes else { throw StoreError.notCanonical }
        let manifest = try ModelManifest.decode(from: manifestBytes)
        try StoreClient.require(manifest)  // `requires.storeClient` above this client: updateRequired for this model only
        try manifest.validate()
        guard manifest.modelId == entry.modelId else { throw StoreError.manifestMismatch("modelId \(manifest.modelId)") }
        guard manifest.variant == variant else { throw StoreError.manifestMismatch("variant \(manifest.variant.rawValue)") }
        guard manifest.origin == entry.origin else { throw StoreError.manifestMismatch("origin \(manifest.origin.rawValue)") }
        guard let release = entry.release, manifest.release == release else {
            throw StoreError.manifestMismatch("release \(manifest.release) != catalogue \(entry.release.map(String.init) ?? "nil")")
        }

        // 2. Already installed?
        let current = try await installs()
        if let existing = Self.installedEntry(in: current, manifest) {
            guard existing.manifestSha256 == digest else {
                throw StoreError.releaseConflict(modelId: manifest.modelId, variant: variant, release: manifest.release)
            }
            return try await mutateInstalls { installs in
                Self.addRequirement(&installs, app: app, manifest: manifest, minRelease: minRelease)
                return Self.installedEntry(in: installs, manifest) ?? existing
            }
        }

        // 2b. Space: refuse before the license prompt and before the first byte when the missing bytes do not fit on the
        // volume of the live blob root (parts already on disk count as written).
        let plan = try Self.plannedFiles(manifest)
        var distinct = Set<String>()
        let bytesTotal = plan.reduce(into: Int64(0)) { if distinct.insert($1.sha256).inserted { $0 += $1.bytes } }
        try preflightSpace(plan: plan)

        // 3. License.
        var acceptedAt: String?
        if manifest.license.acceptance == .clickThrough {
            acceptedAt = current.installed.first {
                $0.modelId == manifest.modelId && $0.licenseId == manifest.license.id && $0.licenseAcceptedAt != nil
            }?.licenseAcceptedAt
            if acceptedAt == nil {
                let prompt = LicensePrompt(modelId: manifest.modelId, displayName: manifest.displayName,
                                           variant: variant, license: manifest.license)
                guard await acceptLicense(prompt) else { throw StoreError.licenseDeclined }
                acceptedAt = ISO8601DateFormatter().string(from: Date())
            }
        }

        // 4. Blobs, protected from GC by an install lease (spec §5.1b) from before the first download.
        guard let source = manifest.source else {  // validate() guarantees it for published/upstream
            throw StoreError.manifestMismatch("missing source")
        }
        let leased = distinct.sorted()
        // Spec §4.4: tell the other processes (and refuse a duplicate) before the first byte moves. Nothing to announce when
        // every blob is already in the store.
        let tracker: DownloadTracker? = distinct.contains { !blobs.contains($0) }
            ? try await claimDownload(modelId: manifest.modelId, variant: variant, bytesTotal: bytesTotal) : nil
        defer { tracker?.finish() }
        try await addInstallDigests(leased)
        let result: InstalledModel
        do {
            var finished = Set<String>()
            var bytesDone: Int64 = 0
            for file in plan {
                try Task.checkCancellation()
                guard finished.insert(file.sha256).inserted else { continue }
                if !blobs.contains(file.sha256) {
                    let url = try HuggingFaceURL.resolve(repo: source.repo, revision: source.revision, path: file.remote)
                    let base = bytesDone
                    let id = manifest.modelId
                    try await Self.downloadBlob(
                        blobs, url: url, bytes: file.bytes, sha256: file.sha256, transport: transport
                    ) { written in
                        tracker?.update(bytesDone: base + written)
                        progress?(InstallProgress(modelId: id, variant: variant, path: file.path,
                                                  bytesDone: base + written, bytesTotal: bytesTotal))
                    }
                }
                bytesDone += file.bytes
            }

            // 5. Manifest + bookkeeping under the store lock.
            let layout = self.layout
            let licenseId = manifest.license.id
            let installedAt = ISO8601DateFormatter().string(from: Date())
            let accepted = acceptedAt
            result = try await mutateInstalls { installs in
                if let existing = Self.installedEntry(in: installs, manifest) {
                    guard existing.manifestSha256 == digest else {
                        throw StoreError.releaseConflict(modelId: manifest.modelId, variant: variant, release: manifest.release)
                    }
                    Self.addRequirement(&installs, app: app, manifest: manifest, minRelease: minRelease)
                    return existing
                }
                let dest = layout.manifestURL(modelId: manifest.modelId, variant: variant, release: manifest.release)
                try BlobStore.makeDirectory(dest.deletingLastPathComponent())
                try AtomicFile.write(manifestBytes, to: dest)
                let record = InstalledModel(
                    modelId: manifest.modelId, variant: variant, release: manifest.release, manifestSha256: digest,
                    origin: manifest.origin, licenseId: licenseId, licenseAcceptedAt: accepted, installedAt: installedAt)
                installs.installed.append(record)
                Self.addRequirement(&installs, app: app, manifest: manifest, minRelease: minRelease)
                return record
            }
        } catch {
            try? await removeInstallDigests(leased)  // best effort; a crash leaves a dead lease that GC ignores
            throw error
        }
        try? await removeInstallDigests(leased)
        return result
    }

    // MARK: - Helpers

    /// `notEnoughSpace` when the bytes still to write exceed the free space of the blob volume. Unknown free space (nil)
    /// does not block: the write itself then fails with the same error on `ENOSPC`.
    fileprivate func preflightSpace(plan: [PlannedFile]) throws {
        let layout = self.layout
        let store = BlobStore(layout: layout)
        var seen = Set<String>()
        let unique = plan.compactMap { f in seen.insert(f.sha256).inserted ? (sha256: f.sha256, bytes: f.bytes) : nil }
        let needed = StoreVolume.missingBytes(
            blobs: unique, contains: { store.contains($0) },
            partBytes: { sha in
                var st = stat()
                return stat(layout.tmpDir.appendingPathComponent(sha + ".part").path, &st) == 0 ? Int64(st.st_size) : nil
            })
        guard needed > 0, let free = StoreVolume.freeBytes(layout: layout, freeSpace: freeSpace), needed > free else { return }
        throw StoreError.notEnoughSpace(needed: needed, free: free, volume: StoreVolume.name(layout: layout))
    }

    static func installedEntry(in installs: Installs, _ m: ModelManifest) -> InstalledModel? {
        installs.installed.first { $0.modelId == m.modelId && $0.variant == m.variant && $0.release == m.release }
    }

    /// Adds `(app, modelId, variant, minRelease)`; an existing requirement for (app, modelId, variant)
    /// keeps one entry with `minRelease = max(old, new)` (spec §5.3).
    static func addRequirement(_ installs: inout Installs, app: String, manifest m: ModelManifest, minRelease: Int) {
        if let i = installs.requirements.firstIndex(where: { $0.app == app && $0.modelId == m.modelId && $0.variant == m.variant }) {
            installs.requirements[i].minRelease = max(installs.requirements[i].minRelease, minRelease)
            return
        }
        installs.requirements.append(
            InstallRequirement(app: app, modelId: m.modelId, variant: m.variant, minRelease: minRelease))
    }

    private static func plannedFiles(_ m: ModelManifest) throws -> [PlannedFile] {
        var out: [PlannedFile] = []
        for name in m.components.keys.sorted() {
            for f in m.components[name]!.files {
                guard let remote = f.remote else { throw FormatError.missingRemote(path: f.path) }
                out.append(PlannedFile(path: f.path, remote: remote, bytes: f.bytes, sha256: f.sha256))
            }
        }
        for path in m.files.keys.sorted() {
            let f = m.files[path]!
            guard let remote = f.remote else { throw FormatError.missingRemote(path: path) }
            out.append(PlannedFile(path: path, remote: remote, bytes: f.bytes, sha256: f.sha256))
        }
        return out
    }

    /// Fetches a small resource completely; refuses a body longer than `limit`.
    private static func fetchWhole(_ url: URL, limit: Int64, transport: any BlobTransport) async throws -> Data {
        let response = try await transport.fetch(url, from: 0)
        guard response.startOffset == 0 else { throw StoreError.integrity("unexpected start offset \(response.startOffset)") }
        var data = Data()
        for try await chunk in response.body {
            data.append(chunk)
            guard Int64(data.count) <= limit else { throw StoreError.integrity("body longer than expected \(limit)") }
            try Task.checkCancellation()
        }
        try Task.checkCancellation()
        return data
    }

    /// Downloads one blob into `tmp/<sha256>.part` (resuming a previous prefix), verifies and publishes it.
    private static func downloadBlob(
        _ blobs: BlobStore, url: URL, bytes: Int64, sha256: String, transport: any BlobTransport,
        onWritten: (Int64) -> Void
    ) async throws {
        let writer = try await blobs.partWriter(for: sha256)
        if blobs.contains(sha256) {  // another process finished it while we waited for the part lock
            writer.abort()
            return
        }
        do {
            if writer.resumeOffset > bytes { try writer.reset() }
            if writer.resumeOffset < bytes {
                let response = try await transport.fetch(url, from: writer.resumeOffset)
                if response.startOffset == 0 {
                    if writer.resumeOffset > 0 { try writer.reset() }
                } else if response.startOffset != writer.resumeOffset {
                    throw StoreError.integrity("unexpected start offset \(response.startOffset) for \(url.lastPathComponent)")
                }
                if let total = response.totalLength, total != bytes {
                    throw StoreError.integrity("server length \(total) != expected \(bytes) for \(url.lastPathComponent)")
                }
                for try await chunk in response.body {
                    guard writer.bytesWritten + Int64(chunk.count) <= bytes else {
                        throw StoreError.integrity("more than \(bytes) bytes received for \(url.lastPathComponent)")
                    }
                    try writer.append(chunk)
                    onWritten(writer.bytesWritten)
                    try Task.checkCancellation()
                }
                try Task.checkCancellation()  // a cancelled stream ends silently
            }
            // Keep the part lock until the blob is published (or the part deleted).
            let verified = try writer.finishKeepingLock()
            try blobs.put(verified, expectedBytes: bytes, expectedSHA256: sha256)
            writer.close()
        } catch let error as StoreError {
            if case .integrity = error { writer.abort() } else { writer.close() }
            throw error
        } catch {
            writer.close()  // transport error / cancellation: keep the part for resume
            throw error
        }
    }
}
