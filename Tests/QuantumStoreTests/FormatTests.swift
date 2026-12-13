import Foundation
import Testing
@testable import QuantumStore

// MARK: - Helpers

enum Fixture {
    static func data(_ name: String) throws -> Data {
        guard let url = Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: nil) else {
            throw FormatError.malformed("missing fixture \(name)")
        }
        return try Data(contentsOf: url)
    }
    static func ltx() throws -> ModelManifest { try ModelManifest.decode(from: data("ltx-2.5-q6.json")) }
    static func local() throws -> ModelManifest { try ModelManifest.decode(from: data("minimax-h3-q8-local.json")) }
    static func catalogue() throws -> Catalogue { try Catalogue.decode(from: data("catalog.json")) }
}

func canonicalString(_ v: JSONValue) -> String { String(decoding: CanonicalJSON.encode(v), as: UTF8.self) }

/// Asserts that `body` throws exactly `expected`.
func expectError(_ expected: FormatError, sourceLocation: SourceLocation = #_sourceLocation,
                 _ body: () throws -> Void) {
    do {
        try body()
        Issue.record("expected \(expected), nothing thrown", sourceLocation: sourceLocation)
    } catch let e as FormatError {
        #expect(e == expected, sourceLocation: sourceLocation)
    } catch {
        Issue.record("expected \(expected), got \(error)", sourceLocation: sourceLocation)
    }
}

/// True if any space / tab / CR / LF occurs outside a JSON string literal.
func hasWhitespaceOutsideStrings(_ data: Data) -> Bool {
    var inString = false, escaped = false
    for b in data {
        if inString {
            if escaped { escaped = false } else if b == 0x5C { escaped = true } else if b == 0x22 { inString = false }
        } else if b == 0x22 {
            inString = true
        } else if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
            return true
        }
    }
    return false
}

// MARK: - Canonical JSON

@Suite struct CanonicalJSONTests {
    @Test func escapingVector() {
        // Swift string: "  \  U+0001  /  é  \n  (newline)
        let s = "q\"b\\s\u{01}/é\nend"
        let bytes = CanonicalJSON.encode(.string(s))
        // Expected, literally: "q\"b\\s\u0001/é\nend"  (é as UTF-8 C3 A9, not escaped)
        let expected: [UInt8] = Array("\"q\\\"b\\\\s\\u0001/".utf8) + [0xC3, 0xA9] + Array("\\nend\"".utf8)
        #expect(Array(bytes) == expected)
    }

    @Test func controlCharacterEscapes() {
        let s = "\u{08}\u{0C}\u{0A}\u{0D}\u{09}\u{00}\u{1F}\u{7F}"
        let expected = Array("\"\\b\\f\\n\\r\\t\\u0000\\u001f".utf8) + [0x7F, 0x22]
        #expect(Array(CanonicalJSON.encode(.string(s))) == expected)
    }

    @Test func keyOrderingByUnicodeScalars() {
        let v = JSONValue.object([
            "b": .int(1), "a": .int(2), "A": .int(3), "é": .int(4), "aa": .int(5),
        ])
        // Scalars: "A"(41) < "a"(61) < "aa" < "b"(62) < "é"(E9)
        #expect(canonicalString(v) == "{\"A\":3,\"a\":2,\"aa\":5,\"b\":1,\"é\":4}")
    }

    @Test func compactScalarsAndNesting() {
        let v = JSONValue.object([
            "z": .array([.int(-5), .int(0), .int(Int64.max), .bool(true), .null]),
            "o": .object([:]),
        ])
        #expect(canonicalString(v) == "{\"o\":{},\"z\":[-5,0,9223372036854775807,true,null]}")
    }

    @Test func nonIntegerNumbersAreRefused() throws {
        #expect(throws: (any Error).self) { try JSONValue(jsonData: Data("{\"a\":1.5}".utf8)) }
        // Integral values written with an exponent are accepted on input but always emitted as plain decimal.
        let exp = try JSONValue(jsonData: Data("{\"a\":1e3}".utf8))
        #expect(canonicalString(exp) == "{\"a\":1000}")
        #expect(throws: FormatError.self) {
            _ = try ModelManifest.decode(from: Data("{\"schema\":\"quantum-model/1\",\"release\":1.5}".utf8))
        }
    }

    @Test func sha256KnownVector() {
        #expect(CanonicalJSON.sha256Hex(Data("abc".utf8))
                == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }
}

// MARK: - Golden fixtures

@Suite struct GoldenFixtureTests {
    static let vectors: [(name: String, sha: String)] = [
        ("ltx-2.5-q6", "5454891f2d83e739bbdb8cb20bd7d74ff8ead38c6aee5e5a6ede02cc56c878b2"),
        ("minimax-h3-q8-local", "b1bc93ef9ede2ee870b7ebdcd60f93a5e65e25c05bbe2d0f59cf503f1e7dafc4"),
        ("catalog", "52c06fb762c0f6d7859084eeeec8fadec0e65e846ee4b191d2d5afe496f8f415"),
    ]

    @Test func manifestsRoundTripToCanonicalTwin() throws {
        for name in ["ltx-2.5-q6", "minimax-h3-q8-local"] {
            let m = try ModelManifest.decode(from: Fixture.data("\(name).json"))
            let twin = try Fixture.data("\(name).canonical.json")
            let once = try m.canonicalData
            #expect(once == twin, "\(name)")
            #expect(try m.canonicalData == once, "encoding twice \(name)")
            // Decoding the canonical bytes yields the same model and the same bytes.
            let again = try ModelManifest.decode(from: twin)
            #expect(again == m)
            #expect(try again.canonicalData == twin)
            try m.validate()
        }
    }

    @Test func catalogueRoundTripsToCanonicalTwin() throws {
        let c = try Fixture.catalogue()
        let twin = try Fixture.data("catalog.canonical.json")
        #expect(try c.canonicalData == twin)
        #expect(try Catalogue.decode(from: twin) == c)
        try c.validate()
    }

    @Test func catalogueEntryCategoryRoundTrips() throws {
        var c = try Fixture.catalogue()
        #expect(c.models.allSatisfy { $0.category == nil })
        let before = try c.canonicalData
        #expect(!String(decoding: before, as: UTF8.self).contains("\"category\""))
        c.models[0].category = "text-encoder"
        let bytes = try c.canonicalData
        #expect(String(decoding: bytes, as: UTF8.self).contains("\"category\":\"text-encoder\""))
        let back = try Catalogue.decode(from: bytes)
        #expect(back.models[0].category == "text-encoder")
        #expect(back == c)
        #expect(try back.canonicalData == bytes)
    }

    @Test func catalogueEntryKindRoundTrips() throws {
        var c = try Fixture.catalogue()
        #expect(c.models.allSatisfy { $0.kind == nil && $0.modelKind == nil })
        #expect(!String(decoding: try c.canonicalData, as: UTF8.self).contains("\"kind\""))
        c.models[0].kind = "text"
        let bytes = try c.canonicalData
        #expect(String(decoding: bytes, as: UTF8.self).contains("\"kind\":\"text\""))
        let back = try Catalogue.decode(from: bytes)
        #expect(back.models[0].kind == "text" && back.models[0].modelKind == .text)
        #expect(back == c)
        #expect(try back.canonicalData == bytes)
        for k in ModelKind.allCases { #expect(ModelKind(rawValue: k.rawValue) == k) }
        #expect(Set(ModelKind.allCases.map(\.rawValue)) == ["video", "image", "upscaler", "music", "text", "safety"])
    }

    /// Readers keep an unknown kind as written (shown under "Other"); the catalogue stays valid.
    @Test func unknownKindIsKeptAndNotRefused() throws {
        var c = try Fixture.catalogue()
        c.models[0].kind = "hologram"
        let back = try Catalogue.decode(from: try c.canonicalData)
        try back.validate()
        #expect(back.models[0].kind == "hologram" && back.models[0].modelKind == nil)
    }

    /// The catalogue as published at sequence 24 (before `kind`): decodes, every `kind` is nil, bytes round-trip unchanged.
    @Test func sequence24CatalogueWithoutKindDecodes() throws {
        let raw = try Fixture.data("catalog-seq24.json")
        let c = try Catalogue.decode(from: raw)
        try c.validate()
        #expect(c.sequence == 24 && c.models.count == 37)
        #expect(c.models.allSatisfy { $0.kind == nil && $0.modelKind == nil })
        #expect(try c.canonicalData == raw)
    }

    @Test func twinsHaveNoTrailingNewlineAndNoSpacing() throws {
        for v in Self.vectors {
            let d = try Fixture.data("\(v.name).canonical.json")
            #expect(d.last != 0x0A)
            #expect(!hasWhitespaceOutsideStrings(d), "\(v.name)")
        }
    }

    @Test func hashVectors() throws {
        for v in Self.vectors {
            let d = try Fixture.data("\(v.name).canonical.json")
            #expect(CanonicalJSON.sha256Hex(d) == v.sha, "\(v.name) twin bytes")
        }
        #expect(try Fixture.ltx().manifestSha256 == Self.vectors[0].sha)
        #expect(try Fixture.local().manifestSha256 == Self.vectors[1].sha)
        #expect(try Fixture.catalogue().canonicalSHA256 == Self.vectors[2].sha)
        // manifest identity is sha256(canonical(jsonValue))
        let m = try Fixture.ltx()
        #expect(try m.manifestSha256 == CanonicalJSON.sha256Hex(CanonicalJSON.encode(m.jsonValue)))
    }

    @Test func jsonValueBridgeRoundTrips() throws {
        let m = try Fixture.ltx()
        #expect(try ModelManifest(jsonValue: m.jsonValue) == m)
        let c = try Fixture.catalogue()
        #expect(try Catalogue(jsonValue: c.jsonValue) == c)
    }

    @Test func otherDocumentsRoundTrip() throws {
        let req = AppRequirements(models: [
            AppRequirement(modelId: "ltx-2.5", minRelease: 3, defaultVariant: .q6, optional: false)])
        #expect(try AppRequirements.decode(from: req.canonicalData) == req)
        #expect(try req.canonicalData == Data(
            "{\"models\":[{\"defaultVariant\":\"q6\",\"minRelease\":3,\"modelId\":\"ltx-2.5\",\"optional\":false}],\"schema\":\"quantum-requirements/1\"}".utf8))

        let store = StoreInfo(blobRootBookmark: nil, lastCatalogSequence: 42, createdAt: "2026-12-20T10:00:00Z")
        #expect(try StoreInfo.decode(from: store.canonicalData) == store)
        // `null` bookmark as written in the spec decodes to nil.
        let spec = Data("{\"schema\":\"quantum-store/1\",\"blobRootBookmark\":null,\"lastCatalogSequence\":42,\"createdAt\":\"x\"}".utf8)
        #expect(try StoreInfo.decode(from: spec).blobRootBookmark == nil)

        let installs = Installs(
            requirements: [InstallRequirement(app: "com.exalandru.qis", modelId: "ltx-2.5", variant: .q6, minRelease: 3)],
            installed: [InstalledModel(modelId: "ltx-2.5", variant: .q6, release: 3, manifestSha256: GoldenFixtureTests.vectors[0].sha,
                                       origin: .published, licenseAcceptedAt: "2026-12-20T10:10:00Z",
                                       installedAt: "2026-12-20T10:20:00Z")])
        #expect(try Installs.decode(from: installs.canonicalData) == installs)
    }
}

// MARK: - Schema handling

@Suite struct SchemaTests {
    @Test func requirementPresentationFieldsRoundTrip() throws {
        let golden = try Fixture.data("requirements-presentation.json")
        let req = try AppRequirements.decode(from: golden)
        #expect(req.models[0].section == "Needed by every job")
        #expect(req.models[0].group == "Hone 1.0")
        #expect(req.models[0].role == "Real-ESRGAN general x4v3 + denoise variant")
        #expect(req.models[1].group == "Hone 1.0")
        #expect(req.models[2].section == "SeedVR2")
        #expect(req.models[2].sectionHint == "install the ones your presets use")
        #expect(req.models[3].section == nil && req.models[3].group == nil && req.models[3].role == nil)
        #expect(try req.canonicalData == golden)   // the fixture is canonical; encoding reproduces it byte for byte
    }

    @Test func requirementWithoutPresentationFieldsKeepsCanonicalJSON() throws {
        let old = Data("{\"models\":[{\"defaultVariant\":\"q6\",\"minRelease\":3,\"modelId\":\"ltx-2.5\",\"optional\":false}],\"schema\":\"quantum-requirements/1\"}".utf8)
        let req = try AppRequirements.decode(from: old)
        #expect(req.models[0].section == nil && req.models[0].sectionHint == nil && req.models[0].group == nil && req.models[0].role == nil)
        #expect(try req.canonicalData == old)   // nil fields are not written
    }

    @Test func unknownFieldsAreIgnoredAndDropped() throws {
        var tree = try JSONValue(jsonData: Fixture.data("ltx-2.5-q6.json"))
        guard case .object(var o) = tree else { Issue.record("not an object"); return }
        o["futureTopLevel"] = .object(["x": .int(1)])
        if case .object(var eng)? = o["engine"] { eng["newEngineField"] = .string("y"); o["engine"] = .object(eng) }
        tree = .object(o)
        let m = try ModelManifest(jsonValue: tree)
        #expect(m == (try Fixture.ltx()))
        #expect(try m.canonicalData == Fixture.data("ltx-2.5-q6.canonical.json"))
    }

    @Test func unknownMajorIsRefused() throws {
        // K-I3: a higher major of a Kit document is `updateRequired` (not corrupt, not unsupported); the app-owned
        // requirements document keeps the exact-identifier rule.
        func expectUpdate(_ schema: String, sourceLocation: SourceLocation = #_sourceLocation, _ body: () throws -> Void) {
            do { try body(); Issue.record("nothing thrown for \(schema)", sourceLocation: sourceLocation) }
            catch let e as StoreError { #expect(e == .updateRequired(.schema(schema)), sourceLocation: sourceLocation) }
            catch { Issue.record("\(error)", sourceLocation: sourceLocation) }
        }
        for (type, schema) in [("model", "quantum-model/2"), ("catalog", "quantum-catalog/2")] {
            let json = "{\"schema\":\"\(schema)\"}"
            if type == "model" {
                expectUpdate(schema) { _ = try ModelManifest.decode(from: Data(json.utf8)) }
            } else {
                expectUpdate(schema) { _ = try Catalogue.decode(from: Data(json.utf8)) }
            }
        }
        expectUpdate("quantum-installs/2") {
            _ = try Installs.decode(from: Data("{\"schema\":\"quantum-installs/2\"}".utf8))
        }
        expectUpdate("quantum-store/2") {
            _ = try StoreInfo.decode(from: Data("{\"schema\":\"quantum-store/2\"}".utf8))
        }
        // A lower major, another name and a malformed version are unsupported, as before.
        for bad in ["quantum-catalog/0", "quantum-other/1", "quantum-catalog/x", "quantum-catalog/1.", "quantum-catalog"] {
            expectError(.unsupportedSchema(bad)) { _ = try Catalogue.decode(from: Data("{\"schema\":\"\(bad)\"}".utf8)) }
        }
        expectError(.unsupportedSchema("quantum-requirements/2")) {
            _ = try AppRequirements.decode(from: Data("{\"schema\":\"quantum-requirements/2\"}".utf8))
        }
    }

    @Test func missingSchemaIsMalformed() {
        expectError(.malformed("missing string field 'schema'")) {
            _ = try ModelManifest.decode(from: Data("{}".utf8))
        }
    }
}

// MARK: - Validation: one failing fixture per rule

@Suite struct ValidationTests {
    @Test func validFixturesPass() throws {
        try Fixture.ltx().validate()
        try Fixture.local().validate()
    }

    @Test func modelId() throws {
        for bad in ["", "a", "A-b", "-ab", ".ab", "ab_c", "ab/c", String(repeating: "a", count: 65)] {
            var m = try Fixture.ltx(); m.modelId = bad
            expectError(.invalidModelId(bad)) { try m.validate() }
        }
        for good in ["ab", "a.b-c", String(repeating: "a", count: 64), "0x"] {
            var m = try Fixture.ltx(); m.modelId = good
            #expect(throws: Never.self) { try m.validate() }
        }
    }

    @Test func release() throws {
        var m = try Fixture.ltx(); m.release = 0
        expectError(.invalidRelease(0)) { try m.validate() }
    }

    @Test func logicalPaths() throws {
        for bad in ["/abs/x.bin", "a//b", "a/./b", "a/../b", "../x", "a/", "", ".", "vae/caf\u{65}\u{301}.bin"] {
            var m = try Fixture.ltx()
            m.components["vae"] = ComponentManifest(precision: .bf16, files: [
                FileEntry(path: bad, remote: "common/vae/x", bytes: 1, sha256: String(repeating: "a", count: 64))])
            m.totalBytes = try Fixture.ltx().totalBytes + 1
            expectError(.invalidPath(bad)) { try m.validate() }
        }
        var m = try Fixture.ltx()
        m.files["../LICENSE"] = AuxiliaryFile(remote: "LICENSE", bytes: 0, sha256: String(repeating: "a", count: 64))
        expectError(.invalidPath("../LICENSE")) { try m.validate() }
    }

    @Test func uniquePathsAcrossComponents() throws {
        var m = try Fixture.ltx()
        var f = m.components["transformer"]!.files[0]
        f.path = "video_vae/ltx-2.5-video-vae-conv-bf16.safetensors"
        m.components["transformer"]!.files.append(f)
        m.totalBytes += f.bytes
        expectError(.duplicatePath(f.path)) { try m.validate() }
    }

    @Test func uniquePathsAcrossComponentAndFilesKeys() throws {
        var m = try Fixture.ltx()
        let existing = m.components["transformer"]!.files[0]
        m.files[existing.path] = AuxiliaryFile(remote: "x", bytes: 5, sha256: existing.sha256)
        m.totalBytes += 5
        expectError(.duplicatePath(existing.path)) { try m.validate() }
    }

    @Test func sha256Format() throws {
        let path = "transformer/model-00001.safetensors"
        for bad in [String(repeating: "A", count: 64), String(repeating: "a", count: 63),
                    String(repeating: "a", count: 65), String(repeating: "g", count: 64), ""] {
            var m = try Fixture.ltx(); m.components["transformer"]!.files[0].sha256 = bad
            expectError(.invalidSHA256(path: path)) { try m.validate() }
        }
        var m = try Fixture.ltx(); m.files["LICENSE"]!.sha256 = "zz"
        expectError(.invalidSHA256(path: "LICENSE")) { try m.validate() }
    }

    @Test func negativeBytes() throws {
        var m = try Fixture.ltx(); m.files["NOTICE"]!.bytes = -1
        expectError(.invalidBytes(path: "NOTICE")) { try m.validate() }
    }

    @Test func totalBytes() throws {
        var m = try Fixture.ltx()
        let actual = m.totalBytes
        m.totalBytes += 1
        expectError(.totalBytesMismatch(declared: actual + 1, actual: actual)) { try m.validate() }
    }

    @Test func nativeVariantRequiresNoQuantization() throws {
        var a = try Fixture.ltx(); a.variant = .native            // native but quantization present
        expectError(.variantQuantizationMismatch(variant: .native, hasQuantization: true)) { try a.validate() }
        var b = try Fixture.ltx(); b.quantization = nil           // q6 but quantization absent
        expectError(.variantQuantizationMismatch(variant: .q6, hasQuantization: false)) { try b.validate() }
        var c = try Fixture.ltx(); c.variant = .native; c.quantization = nil
        #expect(throws: Never.self) { try c.validate() }
    }

    @Test func publishedAndUpstreamRequireSource() throws {
        for origin in [Origin.published, .upstream] {
            var m = try Fixture.ltx(); m.origin = origin; m.source = nil
            expectError(.missingSource(origin: origin)) { try m.validate() }
        }
    }

    @Test func sourceRevisionMustBeFortyHexCommit() throws {
        for bad in ["main", String(repeating: "a", count: 39), String(repeating: "a", count: 41),
                    String(repeating: "A", count: 40), "<commit sha>"] {
            var m = try Fixture.ltx(); m.source!.revision = bad
            expectError(.invalidSourceRevision(bad)) { try m.validate() }
        }
    }

    @Test func provenanceSourcesAreValidated() throws {
        var empty = try Fixture.ltx(); empty.provenance.sources = []
        expectError(.missingProvenanceSources) { try empty.validate() }

        for bad in ["main", String(repeating: "a", count: 39), String(repeating: "A", count: 40)] {
            var m = try Fixture.ltx(); m.provenance.sources[0].revision = bad
            expectError(.invalidProvenanceSource(repo: "Lightricks/LTX-2.5", revision: bad)) { try m.validate() }
        }
        var noRepo = try Fixture.ltx(); noRepo.provenance.sources[0].repo = ""
        expectError(.invalidProvenanceSource(repo: "", revision: noRepo.provenance.sources[0].revision)) { try noRepo.validate() }

        var dup = try Fixture.ltx(); dup.provenance.sources.append(dup.provenance.sources[0])
        expectError(.duplicateProvenanceSource(repo: "Lightricks/LTX-2.5",
                                               revision: "69ecadd4932572caf956135d41cbcdbd697aa442")) { try dup.validate() }

        // Same repo at two revisions, or two repos at one revision, are distinct pairs.
        var ok = try Fixture.ltx()
        ok.provenance.sources.append(ProvenanceSource(repo: "Lightricks/LTX-2.5", revision: String(repeating: "b", count: 40)))
        try ok.validate()
    }

    @Test func provenanceSourcesRoundTripWithRoles() throws {
        let m = try Fixture.ltx()
        #expect(m.provenance.sources.count == 2)
        #expect(m.provenance.sources.map(\.role) == ["transformer", "tokenizer"])
        let back = try ModelManifest.decode(from: m.canonicalData)
        #expect(back.provenance.sources == m.provenance.sources)
        // A source without a role encodes no `role` key.
        let h3 = try Fixture.local()
        #expect(h3.provenance.sources[0].role == nil)
        let text = String(decoding: try h3.canonicalData, as: UTF8.self)
        #expect(text.contains("\"sources\":[{\"repo\":\"MiniMaxAI/MiniMax-H3-Image\",\"revision\":\"8ced6006a1b2c3d4e5f60718293a4b5c6d7e8f90\"}]"))
    }

    @Test func legacySingleSourceProvenanceIsRefused() throws {
        // `sourceRepo` / `sourceRevision` are gone: no alias, no fallback decoding.
        var tree = try JSONValue(jsonData: Fixture.data("ltx-2.5-q6.json"))
        guard case .object(var o) = tree, case .object(var prov)? = o["provenance"] else { Issue.record("shape"); return }
        prov["sourceRepo"] = .string("Lightricks/LTX-2.5")
        prov["sourceRevision"] = .string(String(repeating: "a", count: 40))
        prov["sources"] = nil
        o["provenance"] = .object(prov); tree = .object(o)
        #expect(throws: (any Error).self) { _ = try ModelManifest(jsonValue: tree) }
    }

    @Test func publishedNonFromFileNeedsRemote() throws {
        var m = try Fixture.ltx(); m.components["transformer"]!.files[0].remote = nil
        expectError(.missingRemote(path: "transformer/model-00001.safetensors")) { try m.validate() }
        var n = try Fixture.ltx(); n.files["LICENSE"]!.remote = nil
        expectError(.missingRemote(path: "LICENSE")) { try n.validate() }
        var u = try Fixture.ltx(); u.origin = .upstream;
        u.components["video_vae"]!.files[0].remote = nil
        expectError(.missingRemote(path: "video_vae/ltx-2.5-video-vae-conv-bf16.safetensors")) { try u.validate() }
    }

    @Test func localConversionForbidsSource() throws {
        var m = try Fixture.local(); m.source = SourcePin(repo: "x/y", revision: String(repeating: "a", count: 40))
        expectError(.unexpectedSource(origin: .localConversion)) { try m.validate() }
    }

    @Test func localConversionForbidsRemoteOnConvertedFiles() throws {
        var m = try Fixture.local(); m.components["transformer"]!.files[0].remote = "q8/transformer/model-00001.safetensors"
        expectError(.unexpectedRemote(path: "transformer/model-00001.safetensors")) { try m.validate() }
        var n = try Fixture.local(); n.files["LICENSE"]!.remote = "LICENSE"
        expectError(.unexpectedRemote(path: "LICENSE")) { try n.validate() }
    }

    @Test func localConversionForbidsRemoteOnFromComponents() throws {
        var m = try Fixture.local()
        m.components["text_encoder"]!.files[0].remote = "q8/text_encoder/model-00001.safetensors"
        expectError(.unexpectedRemote(path: "text_encoder/model-00001.safetensors")) { try m.validate() }
    }

    @Test func fromOnlyInLocalConversion() throws {
        for origin in [Origin.published, .upstream] {
            var m = try Fixture.ltx(); m.origin = origin
            m.components["text_encoder"]!.from = ComponentSource(modelId: "qwen3-vl-32b-te", variant: .q8, release: 2)
            expectError(.fromNotAllowed(component: "text_encoder", origin: origin)) { try m.validate() }
        }
    }

    @Test func fromComponentFilesNeedNoRemoteInLocalConversion() throws {
        let m = try Fixture.local()
        #expect(m.components["text_encoder"]?.from?.modelId == "qwen3-vl-32b-te")
        #expect(m.components["text_encoder"]?.files.allSatisfy { $0.remote == nil } == true)
        try m.validate()
    }

    @Test func catalogueSequence() throws {
        for bad in [0, -3] {
            var c = try Fixture.catalogue(); c.sequence = bad
            expectError(.invalidSequence(bad)) { try c.validate() }
        }
        var c = try Fixture.catalogue(); c.sequence = 1
        #expect(throws: Never.self) { try c.validate() }
    }

    @Test func catalogueModelIdsUniqueAndValid() throws {
        var c = try Fixture.catalogue(); c.models[1].modelId = c.models[0].modelId
        expectError(.duplicateModelId("ltx-2.5")) { try c.validate() }
        var d = try Fixture.catalogue(); d.models[0].modelId = "Bad_Id"
        expectError(.invalidModelId("Bad_Id")) { try d.validate() }
    }

    @Test func catalogueVariantKeys() throws {
        var c = try Fixture.catalogue(); c.models[0].variants["q5"] = CatalogueVariant()
        expectError(.invalidVariantKey("q5")) { try c.validate() }
    }
}
