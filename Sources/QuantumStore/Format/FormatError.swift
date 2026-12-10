import Foundation

/// Typed errors of the format layer. Each validation rule has its own case.
public enum FormatError: Error, Equatable, Sendable {
    case malformed(String)
    case unsupportedSchema(String)
    case invalidModelId(String)
    case invalidRelease(Int)
    case invalidPath(String)
    case duplicatePath(String)
    case invalidSHA256(path: String)
    case invalidBytes(path: String)
    case totalBytesMismatch(declared: Int64, actual: Int64)
    case variantQuantizationMismatch(variant: Variant, hasQuantization: Bool)
    case missingSource(origin: Origin)
    case unexpectedSource(origin: Origin)
    case invalidSourceRevision(String)
    case missingProvenanceSources
    case invalidProvenanceSource(repo: String, revision: String)
    case duplicateProvenanceSource(repo: String, revision: String)
    case missingRemote(path: String)
    case unexpectedRemote(path: String)
    case fromNotAllowed(component: String, origin: Origin)
    case invalidSequence(Int)
    case duplicateModelId(String)
    case invalidVariantKey(String)
}
