import Foundation

/// How a document type treats the `schema` string of what it reads.
public enum SchemaPolicy: Sendable {
    /// Only the exact identifier is accepted (documents the Kit does not evolve with a minor, e.g. the apps' requirements).
    case exact
    /// `<name>/<major>` and `<name>/<major>.<minor>`: same name and major, any minor, is accepted; a higher major is
    /// `StoreError.updateRequired`; a lower major or another name is `FormatError.unsupportedSchema` (spec §2.4).
    case tolerant
}

/// A parsed schema string: `<name>/<major>` or `<name>/<major>.<minor>` (digits only).
public struct SchemaVersion: Equatable, Sendable {
    public let name: String
    public let major: Int
    public let minor: Int?

    public init?(_ schema: String) {
        guard let slash = schema.lastIndex(of: "/"), slash != schema.startIndex else { return nil }
        let name = String(schema[schema.startIndex..<slash])
        let version = schema[schema.index(after: slash)...]
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return nil }
        func number(_ s: Substring) -> Int? {
            guard !s.isEmpty, s.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
            return Int(s)
        }
        guard let major = number(parts[0]) else { return nil }
        var minor: Int?
        if parts.count == 2 {
            guard let m = number(parts[1]) else { return nil }
            minor = m
        }
        self.name = name; self.major = major; self.minor = minor
    }

    public enum Outcome: Equatable, Sendable { case compatible, updateRequired, unsupported }

    /// `schema` against the identifier a client of this Kit writes (`expected` is `<name>/<major>`).
    public static func compare(_ schema: String, expected: String) -> Outcome {
        guard let have = SchemaVersion(schema), let want = SchemaVersion(expected), have.name == want.name else { return .unsupported }
        if have.major == want.major { return .compatible }
        return have.major > want.major ? .updateRequired : .unsupported
    }

    /// Throws what `policy` says about `schema`: nothing, `StoreError.updateRequired` or `FormatError.unsupportedSchema`.
    static func require(_ schema: String, expected: String, policy: SchemaPolicy = .tolerant) throws {
        switch policy {
        case .exact:
            guard schema == expected else { throw FormatError.unsupportedSchema(schema) }
        case .tolerant:
            switch compare(schema, expected: expected) {
            case .compatible: return
            case .updateRequired: throw StoreError.updateRequired(.schema(schema))
            case .unsupported: throw FormatError.unsupportedSchema(schema)
            }
        }
    }
}

/// The version of the store client protocol this build speaks (spec §2.2 `requires.storeClient`, §4.1 `minClient`).
/// One constant: a manifest that `requires.storeClient` above it is not installable and not resolvable by this client,
/// and a store whose `store.json` `minClient` is above it refuses every operation of this client.
public enum StoreClient {
    public static let version = 1

    /// `updateRequired` when the manifest needs a newer store client than this one.
    static func require(_ manifest: ModelManifest) throws {
        if manifest.requires.storeClient > version { throw StoreError.updateRequired(.storeClient(manifest.requires.storeClient)) }
    }

    /// The store-level gate, evaluated on the raw `store.json` tree before anything else is read or written:
    /// a newer schema major, or a `minClient` above `version`, is `updateRequired`.
    static func requireAllowed(storeJSON tree: JSONValue) throws {
        if let schema = tree["schema"]?.stringValue {
            if case .updateRequired = SchemaVersion.compare(schema, expected: StoreInfo.schemaIdentifier) {
                throw StoreError.updateRequired(.schema(schema))
            }
        }
        if case .int(let min)? = tree["minClient"], min > Int64(version) {
            throw StoreError.updateRequired(.minClient(Int(clamping: min)))
        }
    }
}
