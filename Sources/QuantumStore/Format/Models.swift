import Foundation

// MARK: - Enums

public enum Variant: String, Codable, Sendable, CaseIterable { case q8, q6, q4, native }
public enum Origin: String, Codable, Sendable, CaseIterable {
    case published
    case localConversion = "local-conversion"
    case upstream
}
/// What a catalogue model is for, the section it is listed under (spec §3.2 `kind`). `text` = text encoders and prompt rewriters, `safety` = safety classifiers (the content filter).
public enum ModelKind: String, Codable, Sendable, CaseIterable, Hashable {
    case video, image, upscaler, music, text, safety
}
public enum Precision: String, Codable, Sendable, CaseIterable { case q8, q6, q4, bf16, fp16, fp32, none }
public enum Acceptance: String, Codable, Sendable, CaseIterable {
    case none
    case clickThrough = "click-through"
}
public enum ContentFilter: String, Codable, Sendable, CaseIterable { case required, none }

// MARK: - Versioned document protocol

/// A top-level document with a `schema` string. `decode(from:)` applies the document's `schemaPolicy` (the exact
/// identifier by default; `.tolerant` accepts any minor of the same major and reports a higher major as
/// `StoreError.updateRequired`) and ignores unknown fields.
public protocol VersionedDocument: Codable, Sendable {
    static var schemaIdentifier: String { get }
    static var schemaPolicy: SchemaPolicy { get }
    var schema: String { get }
}

extension VersionedDocument {
    public static var schemaPolicy: SchemaPolicy { .exact }
}

extension VersionedDocument {
    static func checkSchema(in value: JSONValue) throws {
        guard let schema = value["schema"]?.stringValue else {
            throw FormatError.malformed("missing string field 'schema'")
        }
        try SchemaVersion.require(schema, expected: schemaIdentifier, policy: schemaPolicy)
    }

    /// The value as a `JSONValue` tree.
    public var jsonValue: JSONValue {
        get throws {
            let data = try JSONEncoder().encode(self)
            return try JSONValue(jsonData: data)
        }
    }

    public init(jsonValue: JSONValue) throws {
        try Self.checkSchema(in: jsonValue)
        do {
            let data = try JSONEncoder().encode(jsonValue)
            self = try JSONDecoder().decode(Self.self, from: data)
        } catch let error as DecodingError {
            throw FormatError.malformed(String(describing: error))
        }
    }

    /// Decodes JSON bytes: schema check first, then the typed decode (unknown fields dropped).
    public static func decode(from data: Data) throws -> Self {
        let tree: JSONValue
        do { tree = try JSONValue(jsonData: data) } catch {
            throw FormatError.malformed(String(describing: error))
        }
        return try Self(jsonValue: tree)
    }

    /// Canonical JSON bytes (spec §2.3).
    public var canonicalData: Data {
        get throws { CanonicalJSON.encode(try jsonValue) }
    }

    /// `sha256Hex(CanonicalJSON.encode(jsonValue))`.
    public var canonicalSHA256: String {
        get throws { CanonicalJSON.sha256Hex(try canonicalData) }
    }
}

// MARK: - Shared pieces

public struct Engine: Codable, Sendable, Hashable {
    public var family: String
    public var formatVersion: Int
    public var predicateVersion: Int
    public init(family: String, formatVersion: Int, predicateVersion: Int) {
        self.family = family; self.formatVersion = formatVersion; self.predicateVersion = predicateVersion
    }
}

public struct Quantization: Codable, Sendable, Hashable {
    public var recipe: String
    public var bits: Int
    public var groupSize: Int
    public var componentPrecision: [String: Precision]
    public var keepBF16: [String]?
    public init(recipe: String, bits: Int, groupSize: Int,
                componentPrecision: [String: Precision], keepBF16: [String]? = nil) {
        self.recipe = recipe; self.bits = bits; self.groupSize = groupSize
        self.componentPrecision = componentPrecision; self.keepBF16 = keepBF16
    }
}

public struct Converter: Codable, Sendable, Hashable {
    public var repo: String
    public var commit: String
    public init(repo: String, commit: String) { self.repo = repo; self.commit = commit }
}

/// One upstream repository a model was built from, pinned to a commit (spec §2.2 `provenance.sources[]`).
public struct ProvenanceSource: Codable, Sendable, Hashable {
    public var repo: String
    public var revision: String
    /// Free text: what this source contributes (`transformer`, `style: retroanime`, …).
    public var role: String?
    public init(repo: String, revision: String, role: String? = nil) {
        self.repo = repo; self.revision = revision; self.role = role
    }
}

public struct Provenance: Codable, Sendable, Hashable {
    /// Every upstream repo the model is built from; non-empty, unique by (repo, revision).
    public var sources: [ProvenanceSource]
    public var converter: Converter?
    public var createdAt: String
    public init(sources: [ProvenanceSource], converter: Converter? = nil, createdAt: String) {
        self.sources = sources; self.converter = converter; self.createdAt = createdAt
    }
}

public struct License: Codable, Sendable, Hashable {
    public var id: String
    public var name: String
    public var file: String?
    public var notice: String?
    public var acceptance: Acceptance
    public var restrictions: [String]?
    public var label: String?
    public var contentFilter: ContentFilter
    public init(id: String, name: String, file: String? = nil, notice: String? = nil,
                acceptance: Acceptance, restrictions: [String]? = nil, label: String? = nil,
                contentFilter: ContentFilter) {
        self.id = id; self.name = name; self.file = file; self.notice = notice
        self.acceptance = acceptance; self.restrictions = restrictions; self.label = label
        self.contentFilter = contentFilter
    }
}

/// A repository pinned to a commit (manifest `source`, catalogue `upstream`).
public struct SourcePin: Codable, Sendable, Hashable {
    public var repo: String
    public var revision: String
    public init(repo: String, revision: String) { self.repo = repo; self.revision = revision }
}

public struct Requires: Codable, Sendable, Hashable {
    public var storeClient: Int
    public var recommendedMemoryGB: Int?
    public init(storeClient: Int, recommendedMemoryGB: Int? = nil) {
        self.storeClient = storeClient; self.recommendedMemoryGB = recommendedMemoryGB
    }
}

public struct FileEntry: Codable, Sendable, Hashable {
    public var path: String
    public var remote: String?
    public var bytes: Int64
    public var sha256: String
    public init(path: String, remote: String? = nil, bytes: Int64, sha256: String) {
        self.path = path; self.remote = remote; self.bytes = bytes; self.sha256 = sha256
    }
}

/// Entry of the manifest `files` map (non-component files; the logical path is the map key).
public struct AuxiliaryFile: Codable, Sendable, Hashable {
    public var remote: String?
    public var bytes: Int64
    public var sha256: String
    public init(remote: String? = nil, bytes: Int64, sha256: String) {
        self.remote = remote; self.bytes = bytes; self.sha256 = sha256
    }
}

public struct ComponentSource: Codable, Sendable, Hashable {
    public var modelId: String
    public var variant: Variant
    public var release: Int
    public init(modelId: String, variant: Variant, release: Int) {
        self.modelId = modelId; self.variant = variant; self.release = release
    }
}

public struct ComponentManifest: Codable, Sendable, Hashable {
    public var precision: Precision
    public var files: [FileEntry]
    public var from: ComponentSource?
    public init(precision: Precision, files: [FileEntry], from: ComponentSource? = nil) {
        self.precision = precision; self.files = files; self.from = from
    }
}

// MARK: - Manifest

public struct ModelManifest: VersionedDocument, Hashable {
    public static let schemaIdentifier = "quantum-model/1"
    public static var schemaPolicy: SchemaPolicy { .tolerant }

    public var schema: String
    public var modelId: String
    public var displayName: String
    public var variant: Variant
    public var release: Int
    public var origin: Origin
    public var engine: Engine
    public var quantization: Quantization?
    public var provenance: Provenance
    public var license: License
    public var source: SourcePin?
    public var requires: Requires
    public var components: [String: ComponentManifest]
    public var files: [String: AuxiliaryFile]
    public var totalBytes: Int64

    public init(schema: String = ModelManifest.schemaIdentifier, modelId: String, displayName: String,
                variant: Variant, release: Int, origin: Origin, engine: Engine,
                quantization: Quantization? = nil, provenance: Provenance, license: License,
                source: SourcePin? = nil, requires: Requires,
                components: [String: ComponentManifest], files: [String: AuxiliaryFile],
                totalBytes: Int64) {
        self.schema = schema; self.modelId = modelId; self.displayName = displayName
        self.variant = variant; self.release = release; self.origin = origin; self.engine = engine
        self.quantization = quantization; self.provenance = provenance; self.license = license
        self.source = source; self.requires = requires; self.components = components
        self.files = files; self.totalBytes = totalBytes
    }

    /// Manifest identity (spec §2.3): sha256 of the canonical bytes.
    public var manifestSha256: String {
        get throws { try canonicalSHA256 }
    }
}

// MARK: - Catalogue

public struct CatalogueLicense: Codable, Sendable, Hashable {
    public var id: String
    public var name: String?
    public var acceptance: Acceptance
    public var restrictions: [String]?
    public var label: String?
    public init(id: String, name: String? = nil, acceptance: Acceptance,
                restrictions: [String]? = nil, label: String? = nil) {
        self.id = id; self.name = name; self.acceptance = acceptance
        self.restrictions = restrictions; self.label = label
    }
}

public struct ManifestReference: Codable, Sendable, Hashable {
    public var repo: String
    public var revision: String
    public var path: String
    public var sha256: String
    public var bytes: Int64
    /// `"model"` (default when absent) or `"dataset"`: the kind of Hugging Face repo that hosts the manifest.
    /// Kept as written so an unknown value does not fail the catalogue; `HuggingFaceURL.resolve(manifest:)` refuses it.
    public var repoType: String?
    public init(repo: String, revision: String, path: String, sha256: String, bytes: Int64, repoType: String? = nil) {
        self.repo = repo; self.revision = revision; self.path = path
        self.sha256 = sha256; self.bytes = bytes; self.repoType = repoType
    }
}

public struct CatalogueVariant: Codable, Sendable, Hashable {
    public var manifest: ManifestReference?
    public var totalBytes: Int64?
    public var estimatedBytes: Int64?
    public init(manifest: ManifestReference? = nil, totalBytes: Int64? = nil, estimatedBytes: Int64? = nil) {
        self.manifest = manifest; self.totalBytes = totalBytes; self.estimatedBytes = estimatedBytes
    }
}

public struct CatalogueEntry: Codable, Sendable, Hashable {
    public var modelId: String
    public var displayName: String
    public var origin: Origin
    public var license: CatalogueLicense
    public var release: Int?
    public var upstream: SourcePin?
    /// Model type (spec §3.1); absent in older catalogues. Unknown values are kept as written.
    public var category: String?
    /// Section the model is listed under (spec §3.2 `kind`): required for new publications, absent in older catalogues.
    /// Kept as the string written so an unknown value never fails the catalogue; `modelKind` is the typed view.
    public var kind: String?
    /// `kind` as a `ModelKind`; nil when absent or not one of the known values (shown under "Other").
    public var modelKind: ModelKind? { kind.flatMap(ModelKind.init(rawValue:)) }
    /// Keys are `Variant` raw values (kept as strings so the JSON object shape is preserved).
    public var variants: [String: CatalogueVariant]
    public init(modelId: String, displayName: String, origin: Origin, license: CatalogueLicense,
                release: Int? = nil, upstream: SourcePin? = nil, category: String? = nil, kind: String? = nil,
                variants: [String: CatalogueVariant]) {
        self.modelId = modelId; self.displayName = displayName; self.origin = origin
        self.license = license; self.release = release; self.upstream = upstream
        self.category = category; self.kind = kind
        self.variants = variants
    }
}

public struct Catalogue: VersionedDocument, Hashable {
    public static let schemaIdentifier = "quantum-catalog/1"
    public static var schemaPolicy: SchemaPolicy { .tolerant }
    public var schema: String
    public var sequence: Int
    public var generatedAt: String
    /// The entries this client understands. An entry it cannot fully understand is not here (see `skippedEntryCount`).
    public var models: [CatalogueEntry]
    /// How many entries of the document were left out because this client cannot fully understand them (an unknown
    /// `origin` / `acceptance`, a missing required field, a wrong type, no known variant). Not part
    /// of the JSON: it is a property of the reader. The Models sheet says "N models need a newer version of <app>".
    public var skippedEntryCount: Int

    private enum CodingKeys: String, CodingKey { case schema, sequence, generatedAt, models }

    public init(schema: String = Catalogue.schemaIdentifier, sequence: Int, generatedAt: String,
                models: [CatalogueEntry], skippedEntryCount: Int = 0) {
        self.schema = schema; self.sequence = sequence
        self.generatedAt = generatedAt; self.models = models; self.skippedEntryCount = skippedEntryCount
    }

    /// Per-entry tolerant: the document-level fields are required, every entry is decoded on its own and an entry that
    /// fails is skipped and counted, never defaulted (an unknown `acceptance` is never read as `none`).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema = try c.decode(String.self, forKey: .schema)
        sequence = try c.decode(Int.self, forKey: .sequence)
        generatedAt = try c.decode(String.self, forKey: .generatedAt)
        let raw = try c.decode([JSONValue].self, forKey: .models)
        var kept: [CatalogueEntry] = []
        var skipped = 0
        for element in raw {
            if let entry = CatalogueEntry.decodeKnown(element) { kept.append(entry) } else { skipped += 1 }
        }
        models = kept; skippedEntryCount = skipped
    }
}

extension CatalogueEntry {
    /// The entry this client can fully understand, or nil. Variant keys that are not a `Variant` are dropped from the
    /// entry (they stay out of the UI); an entry left with no known variant is nil. (The model id rules stay in `validate()`.)
    static func decodeKnown(_ element: JSONValue) -> CatalogueEntry? {
        guard case .object(var object) = element else { return nil }
        if case .object(let variants)? = object["variants"], !variants.isEmpty {
            let known = variants.filter { Variant(rawValue: $0.key) != nil }
            if known.isEmpty { return nil }
            object["variants"] = .object(known)
        }
        guard let data = try? JSONEncoder().encode(JSONValue.object(object)),
              let entry = try? JSONDecoder().decode(CatalogueEntry.self, from: data) else { return nil }
        return entry
    }
}

// MARK: - App requirements, store.json, installs.json

public struct AppRequirement: Codable, Sendable, Hashable {
    public var modelId: String
    public var minRelease: Int
    public var defaultVariant: Variant
    public var optional: Bool
    /// Presentation fields read only by the in-app Models sheet (spec §3.3); absent = nil.
    /// Heading the row is listed under, e.g. `"SeedVR2"`.
    public var section: String?
    /// One line under the section heading.
    public var sectionHint: String?
    /// Requirements sharing a `group` are shown as one row with that name (installed when all its models are).
    public var group: String?
    /// One line under the row name.
    public var role: String?
    public init(modelId: String, minRelease: Int, defaultVariant: Variant, optional: Bool,
                section: String? = nil, sectionHint: String? = nil, group: String? = nil, role: String? = nil) {
        self.modelId = modelId; self.minRelease = minRelease
        self.defaultVariant = defaultVariant; self.optional = optional
        self.section = section; self.sectionHint = sectionHint; self.group = group; self.role = role
    }
}

public struct AppRequirements: VersionedDocument, Hashable {
    public static let schemaIdentifier = "quantum-requirements/1"
    public var schema: String
    public var models: [AppRequirement]
    public init(schema: String = AppRequirements.schemaIdentifier, models: [AppRequirement]) {
        self.schema = schema; self.models = models
    }
}

public struct StoreInfo: VersionedDocument, Hashable {
    public static let schemaIdentifier = "quantum-store/1"
    public static var schemaPolicy: SchemaPolicy { .tolerant }
    public var schema: String
    /// Base64 of the security-scoped bookmark of the relocated blob root; absent/null when not relocated.
    public var blobRootBookmark: String?
    public var lastCatalogSequence: Int?
    /// SHA-256 of the last accepted catalogue bytes (spec §4.1).
    public var lastCatalogSha256: String?
    public var createdAt: String
    /// Set only between the commit point of a blob relocation and the end of the old-location deletion
    /// (spec §4.3): base64 bookmark of the previous blob root, or `"root"` for the store root.
    public var oldBlobRootBookmark: String?
    public init(schema: String = StoreInfo.schemaIdentifier, blobRootBookmark: String? = nil,
                lastCatalogSequence: Int? = nil, createdAt: String,
                lastCatalogSha256: String? = nil, oldBlobRootBookmark: String? = nil) {
        self.schema = schema; self.blobRootBookmark = blobRootBookmark
        self.lastCatalogSequence = lastCatalogSequence; self.createdAt = createdAt
        self.lastCatalogSha256 = lastCatalogSha256; self.oldBlobRootBookmark = oldBlobRootBookmark
    }
}

public struct InstallRequirement: Codable, Sendable, Hashable {
    public var app: String
    public var modelId: String
    public var variant: Variant
    public var minRelease: Int
    public init(app: String, modelId: String, variant: Variant, minRelease: Int) {
        self.app = app; self.modelId = modelId; self.variant = variant; self.minRelease = minRelease
    }
}

public struct InstalledModel: Codable, Sendable, Hashable {
    public var modelId: String
    public var variant: Variant
    public var release: Int
    public var manifestSha256: String
    public var origin: Origin
    public var licenseId: String?
    public var licenseAcceptedAt: String?
    public var installedAt: String
    public init(modelId: String, variant: Variant, release: Int, manifestSha256: String, origin: Origin,
                licenseId: String? = nil, licenseAcceptedAt: String? = nil, installedAt: String) {
        self.modelId = modelId; self.variant = variant; self.release = release
        self.manifestSha256 = manifestSha256; self.origin = origin
        self.licenseId = licenseId; self.licenseAcceptedAt = licenseAcceptedAt; self.installedAt = installedAt
    }
}

public struct Installs: VersionedDocument, Hashable {
    public static let schemaIdentifier = "quantum-installs/1"
    public static var schemaPolicy: SchemaPolicy { .tolerant }
    public var schema: String
    public var requirements: [InstallRequirement]
    public var installed: [InstalledModel]
    public init(schema: String = Installs.schemaIdentifier, requirements: [InstallRequirement],
                installed: [InstalledModel]) {
        self.schema = schema; self.requirements = requirements; self.installed = installed
    }

    private enum CodingKeys: String, CodingKey { case schema, requirements, installed }

    /// The entries this client understands. An entry it cannot decode (an unknown variant, a missing field) is not
    /// listed here; `ModelStore` keeps its raw JSON and writes it back untouched (`InstallsDocument`).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema = try c.decode(String.self, forKey: .schema)
        requirements = EntryDecoding.split(try c.decode([JSONValue].self, forKey: .requirements)).known.map(\.value)
        installed = EntryDecoding.split(try c.decode([JSONValue].self, forKey: .installed)).known.map(\.value)
    }
}

/// Entry-by-entry decoding of an array whose elements a newer writer may extend.
enum EntryDecoding {
    struct Known<T> { var value: T; var raw: JSONValue }
    struct Foreign { var index: Int; var raw: JSONValue }

    static func split<T: Decodable>(_ elements: [JSONValue]) -> (known: [Known<T>], foreign: [Foreign]) {
        var known: [Known<T>] = []
        var foreign: [Foreign] = []
        for (index, element) in elements.enumerated() {
            if let data = try? JSONEncoder().encode(element), let value = try? JSONDecoder().decode(T.self, from: data) {
                known.append(Known(value: value, raw: element))
            } else {
                foreign.append(Foreign(index: index, raw: element))
            }
        }
        return (known, foreign)
    }
}
