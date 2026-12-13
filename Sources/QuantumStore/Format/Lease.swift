import Foundation

/// Per-process lease (spec §5.1b): models in use and blobs of installs in progress. Both lists are
/// multisets (one occurrence per `resolve` / per running install).
public struct Lease: VersionedDocument, Hashable {
    public static let schemaIdentifier = "quantum-lease/1"
    public static var schemaPolicy: SchemaPolicy { .tolerant }
    public var schema: String
    public var pid: Int
    /// `"<pbi_start_tvsec>.<pbi_start_tvusec zero-padded to 6>"`.
    public var processStart: String
    public var bundleId: String
    public var manifests: [String]
    public var installDigests: [String]
    public init(schema: String = Lease.schemaIdentifier, pid: Int, processStart: String, bundleId: String,
                manifests: [String] = [], installDigests: [String] = []) {
        self.schema = schema; self.pid = pid; self.processStart = processStart; self.bundleId = bundleId
        self.manifests = manifests; self.installDigests = installDigests
    }
}
