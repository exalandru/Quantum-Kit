import Foundation

extension ModelStore {
    /// Registers a `local-conversion` manifest and the files a converter produced (spec §5.6).
    /// `files` maps the logical path of every non-`from` file to its produced file.
    public func registerLocalConversion(
        manifest: ModelManifest,
        files: [String: VerifiedFile],
        app: String,
        minRelease: Int,
        licenseAcceptedAt: String?
    ) async throws -> InstalledModel {
        try manifest.validate()
        guard manifest.origin == .localConversion else {
            throw StoreError.manifestMismatch("origin \(manifest.origin.rawValue)")
        }
        try await requireOnline()

        // Files: every non-`from` file supplied with matching bytes/sha, nothing else.
        var expected: [String: (bytes: Int64, sha256: String)] = [:]
        for name in manifest.components.keys.sorted() where manifest.components[name]!.from == nil {
            for f in manifest.components[name]!.files { expected[f.path] = (f.bytes, f.sha256) }
        }
        for (path, f) in manifest.files { expected[path] = (f.bytes, f.sha256) }
        for path in files.keys.sorted() where expected[path] == nil {
            throw StoreError.integrity("unexpected file \(path)")
        }
        for path in expected.keys.sorted() {
            guard let given = files[path] else { throw StoreError.integrity("missing file \(path)") }
            let want = expected[path]!
            guard given.bytes == want.bytes, given.sha256 == want.sha256 else {
                throw StoreError.integrity("\(path): measured \(given.bytes) bytes / \(given.sha256), manifest \(want.bytes) / \(want.sha256)")
            }
        }
        try Self.checkDependencies(manifest, installs: try await installs(), layout: layout)

        let manifestBytes = try manifest.canonicalData
        let digest = CanonicalJSON.sha256Hex(manifestBytes)

        // Publish the blobs under an install lease (they exist before the manifest does).
        let leased = Set(expected.values.map(\.sha256)).sorted()
        try await addInstallDigests(leased)
        let result: InstalledModel
        do {
            for path in expected.keys.sorted() {
                let want = expected[path]!
                try blobs.put(files[path]!, expectedBytes: want.bytes, expectedSHA256: want.sha256)
            }
            let layout = self.layout
            let installedAt = ISO8601DateFormatter().string(from: Date())
            result = try await mutateInstalls { installs in
                if let existing = Self.installedEntry(in: installs, manifest) {
                    guard existing.manifestSha256 == digest else {
                        throw StoreError.releaseConflict(modelId: manifest.modelId, variant: manifest.variant, release: manifest.release)
                    }
                    Self.addRequirement(&installs, app: app, manifest: manifest, minRelease: minRelease)
                    return existing
                }
                try Self.checkDependencies(manifest, installs: installs, layout: layout)
                let dest = layout.manifestURL(modelId: manifest.modelId, variant: manifest.variant, release: manifest.release)
                try BlobStore.makeDirectory(dest.deletingLastPathComponent())
                try AtomicFile.write(manifestBytes, to: dest)
                let record = InstalledModel(
                    modelId: manifest.modelId, variant: manifest.variant, release: manifest.release,
                    manifestSha256: digest, origin: manifest.origin, licenseId: manifest.license.id,
                    licenseAcceptedAt: licenseAcceptedAt, installedAt: installedAt)
                installs.installed.append(record)
                Self.addRequirement(&installs, app: app, manifest: manifest, minRelease: minRelease)
                return record
            }
        } catch {
            try? await removeInstallDigests(leased)
            throw error
        }
        try? await removeInstallDigests(leased)
        return result
    }

    /// Every `from` component must name an installed release whose manifest lists the same file.
    private static func checkDependencies(_ manifest: ModelManifest, installs: Installs, layout: StoreLayout) throws {
        for name in manifest.components.keys.sorted() {
            let comp = manifest.components[name]!
            guard let from = comp.from else { continue }
            let label = "\(from.modelId)/\(from.variant.rawValue)/\(from.release)"
            guard let entry = installs.installed.first(where: {
                $0.modelId == from.modelId && $0.variant == from.variant && $0.release == from.release
            }) else { throw StoreError.missingDependency(label) }
            let url = layout.manifestURL(modelId: from.modelId, variant: from.variant, release: from.release)
            guard let bytes = try? Data(contentsOf: url), CanonicalJSON.sha256Hex(bytes) == entry.manifestSha256,
                  let dep = try? ModelManifest.decode(from: bytes)
            else { throw StoreError.corrupt(path: url.path) }
            let listed = dep.allFileRecords
            for f in comp.files {
                guard let d = listed.first(where: { $0.path == f.path }) else {
                    throw StoreError.integrity("\(label) does not list \(f.path)")
                }
                guard d.bytes == f.bytes, d.sha256 == f.sha256 else {
                    throw StoreError.integrity("\(f.path) differs from \(label): \(d.bytes)/\(d.sha256) vs \(f.bytes)/\(f.sha256)")
                }
            }
        }
    }
}
