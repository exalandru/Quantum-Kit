import Foundation

private func isLowerHex(_ s: String, length: Int) -> Bool {
    s.utf8.count == length && s.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
}

/// `^[a-z0-9][a-z0-9.-]{1,63}$` (spec §1), checked on bytes (no regex engine, no locale).
func isValidModelId(_ s: String) -> Bool {
    let b = Array(s.utf8)
    guard b.count >= 2, b.count <= 64 else { return false }
    func alnum(_ c: UInt8) -> Bool { (c >= 0x30 && c <= 0x39) || (c >= 0x61 && c <= 0x7A) }
    guard alnum(b[0]) else { return false }
    return b.dropFirst().allSatisfy { alnum($0) || $0 == 0x2E || $0 == 0x2D }
}

/// Relative, `/`-separated, no empty / `.` / `..` segment, no leading `/`, Unicode NFC (spec §1).
func isValidLogicalPath(_ s: String) -> Bool {
    guard !s.isEmpty, !s.hasPrefix("/") else { return false }
    // Swift `==` compares canonical equivalence, so compare the scalars to detect non-NFC input.
    guard s.unicodeScalars.elementsEqual(s.precomposedStringWithCanonicalMapping.unicodeScalars) else { return false }
    return s.split(separator: "/", omittingEmptySubsequences: false)
        .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
}

extension ModelManifest {
    /// Validates spec §1 and §2.2. Throws the first violated rule as a `FormatError`.
    public func validate() throws {
        try SchemaVersion.require(schema, expected: Self.schemaIdentifier, policy: Self.schemaPolicy)
        guard isValidModelId(modelId) else { throw FormatError.invalidModelId(modelId) }
        guard release >= 1 else { throw FormatError.invalidRelease(release) }

        // variant == native <=> quantization == nil
        if (variant == .native) != (quantization == nil) {
            throw FormatError.variantQuantizationMismatch(variant: variant, hasQuantization: quantization != nil)
        }

        // provenance.sources: non-empty, each repo non-empty and revision a 40-hex commit, (repo, revision) unique.
        guard !provenance.sources.isEmpty else { throw FormatError.missingProvenanceSources }
        var seenSources = Set<String>()
        for s in provenance.sources {
            guard !s.repo.isEmpty, isLowerHex(s.revision, length: 40) else {
                throw FormatError.invalidProvenanceSource(repo: s.repo, revision: s.revision)
            }
            guard seenSources.insert(s.repo + "\u{0}" + s.revision).inserted else {
                throw FormatError.duplicateProvenanceSource(repo: s.repo, revision: s.revision)
            }
        }

        // Source rules by origin.
        switch origin {
        case .published, .upstream:
            guard let source else { throw FormatError.missingSource(origin: origin) }
            guard isLowerHex(source.revision, length: 40) else {
                throw FormatError.invalidSourceRevision(source.revision)
            }
        case .localConversion:
            if source != nil { throw FormatError.unexpectedSource(origin: origin) }
        }

        // Flatten every file with its logical path, remote and whether it comes from a `from` component.
        struct Item { var path: String; var remote: String?; var bytes: Int64; var sha256: String; var isFrom: Bool }
        var items: [Item] = []
        for name in components.keys.sorted() {
            let component = components[name]!
            if component.from != nil, origin != .localConversion {
                throw FormatError.fromNotAllowed(component: name, origin: origin)
            }
            for f in component.files {
                items.append(Item(path: f.path, remote: f.remote, bytes: f.bytes, sha256: f.sha256,
                                  isFrom: component.from != nil))
            }
        }
        for path in files.keys.sorted() {
            let f = files[path]!
            items.append(Item(path: path, remote: f.remote, bytes: f.bytes, sha256: f.sha256, isFrom: false))
        }

        var seen = Set<String>()
        var sum: Int64 = 0
        for item in items {
            guard isValidLogicalPath(item.path) else { throw FormatError.invalidPath(item.path) }
            guard seen.insert(item.path).inserted else { throw FormatError.duplicatePath(item.path) }
            guard isLowerHex(item.sha256, length: 64) else { throw FormatError.invalidSHA256(path: item.path) }
            guard item.bytes >= 0 else { throw FormatError.invalidBytes(path: item.path) }
            if let remote = item.remote, !isValidLogicalPath(remote) { throw FormatError.invalidPath(remote) }
            switch origin {
            case .published, .upstream:
                if !item.isFrom, item.remote == nil { throw FormatError.missingRemote(path: item.path) }
            case .localConversion:
                if item.remote != nil { throw FormatError.unexpectedRemote(path: item.path) }
            }
            let (next, overflow) = sum.addingReportingOverflow(item.bytes)
            guard !overflow else { throw FormatError.totalBytesMismatch(declared: totalBytes, actual: Int64.max) }
            sum = next
        }
        guard sum == totalBytes else { throw FormatError.totalBytesMismatch(declared: totalBytes, actual: sum) }
    }
}

extension Catalogue {
    /// Validates spec §3: `sequence` ≥ 1, unique valid modelIds, variant keys are known variants. This is the WRITER's check
    /// (a publisher must never emit a key no client knows). A READER never reaches the key rule with a document of a newer
    /// writer: `Catalogue.init(from:)` leaves unknown variant keys out of their entry before `validate()` runs.
    public func validate() throws {
        try SchemaVersion.require(schema, expected: Self.schemaIdentifier, policy: Self.schemaPolicy)
        guard sequence >= 1 else { throw FormatError.invalidSequence(sequence) }
        var seen = Set<String>()
        for entry in models {
            guard isValidModelId(entry.modelId) else { throw FormatError.invalidModelId(entry.modelId) }
            guard seen.insert(entry.modelId).inserted else { throw FormatError.duplicateModelId(entry.modelId) }
            for key in entry.variants.keys where Variant(rawValue: key) == nil {
                throw FormatError.invalidVariantKey(key)
            }
        }
    }
}
