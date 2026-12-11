import Foundation
import QuantumStore

/// A model the app produces itself on the user's Mac (spec §5.6, ADR 0006): it has no catalogue manifest to download.
/// The app registers one `LocalConverter` per model id with `AppModels(…, localConverters:)`; the Models sheet then shows
/// the model as a row (license step, Get / Cancel / Retry, Remove) and QuantumKit only orchestrates: licence, `from`
/// dependencies, progress, cancel, cleanup. The app downloads, converts and ends `install` with
/// `LocalConversionContext.register(manifest:files:)`.
///
/// A converter takes precedence over a catalogue entry of the same id (a catalogue may list the model as
/// `origin: local-conversion` for its size; the converter then supplies the same facts from the app). The requirements
/// JSON needs no marker: a requirement whose id has a converter is a conversion row.
public protocol LocalConverter: Sendable {
    var modelId: String { get }
    var displayName: String { get }
    /// Shown in the click-through step. `acceptance: .clickThrough` makes the step appear until the license id has
    /// been accepted for this model on this Mac (recorded as `licenseAcceptedAt`, as for downloads).
    var license: CatalogueLicense { get }
    /// Link to the license, shown when `licenseText` is nil.
    var licenseURL: URL? { get }
    /// The license text, when the app has it (bundled or read from the source repo).
    var licenseText: String? { get }
    /// Model type for browsing (spec §3.1), optional.
    var category: String? { get }
    /// Section for browsing (spec §3.2 `kind`: video, image, upscaler, music, text, safety), optional.
    var kind: String? { get }
    /// Variants the converter can produce, in the order the app prefers.
    var variants: [Variant] { get }
    /// Bytes `install` downloads for the variant (the sheet's progress total and space check).
    func downloadBytes(for variant: Variant) -> Int64
    /// Bytes the converted model occupies in the store (the row's size, the space check).
    func producedBytes(for variant: Variant) -> Int64
    /// Catalogue models the produced manifest references with `from` components: installed first, through the normal
    /// catalogue path, under this app's requirement.
    func dependencies(for variant: Variant) -> [LocalConversionDependency]
    /// Downloads and converts, then calls `context.register(manifest:files:)`. Throws on failure; honours task
    /// cancellation (`context.checkCancellation()`); reports through `progress`. Files must come from
    /// `context.makeWriter()` so QuantumKit can delete them when the run ends without a registration.
    func install(variant: Variant, progress: @escaping @Sendable (ConversionProgress) -> Void,
                 context: LocalConversionContext) async throws
}

public extension LocalConverter {
    var licenseURL: URL? { nil }
    var licenseText: String? { nil }
    var category: String? { nil }
    var kind: String? { nil }
    func dependencies(for variant: Variant) -> [LocalConversionDependency] { [] }
}

/// A catalogue model a conversion needs installed first (a `from` component's source).
public struct LocalConversionDependency: Sendable, Hashable {
    public var modelId: String
    public var variant: Variant
    public var minRelease: Int
    public init(modelId: String, variant: Variant, minRelease: Int = 1) {
        self.modelId = modelId; self.variant = variant; self.minRelease = minRelease
    }
}

public enum ConversionPhase: Equatable, Sendable { case downloading, converting }

/// What a converter reports: bytes of the current phase (download bytes, or converted bytes of `producedBytes`).
public struct ConversionProgress: Equatable, Sendable {
    public var phase: ConversionPhase
    public var doneBytes: Int64
    public var totalBytes: Int64
    public init(phase: ConversionPhase, doneBytes: Int64, totalBytes: Int64) {
        self.phase = phase; self.doneBytes = doneBytes; self.totalBytes = totalBytes
    }
}

/// What QuantumKit hands a running converter.
public final class LocalConversionContext: @unchecked Sendable {
    public let variant: Variant
    public let store: ModelStore
    /// The requirement key the model is recorded under.
    public let app: String
    public let minRelease: Int
    /// Set when this model's click-through license was accepted (now, or earlier on this Mac).
    public let licenseAcceptedAt: String?
    private let lock = NSLock()
    private var writers: [HashingWriter] = []

    init(variant: Variant, store: ModelStore, app: String, minRelease: Int, licenseAcceptedAt: String?) {
        self.variant = variant; self.store = store; self.app = app
        self.minRelease = minRelease; self.licenseAcceptedAt = licenseAcceptedAt
    }

    /// A new file in the store's `tmp/` (same volume as the blobs). Files that are not published by `register` are deleted
    /// when the run ends, whether it succeeded, failed or was cancelled.
    public func makeWriter() throws -> HashingWriter {
        let w = try store.blobs.makeWriter()
        lock.withLock { writers.append(w) }
        return w
    }

    public func checkCancellation() throws { try Task.checkCancellation() }

    /// `ModelStore.registerLocalConversion` with this run's app key, `minRelease` and `licenseAcceptedAt`.
    @discardableResult
    public func register(manifest: ModelManifest, files: [String: VerifiedFile]) async throws -> InstalledModel {
        try await store.registerLocalConversion(manifest: manifest, files: files, app: app, minRelease: minRelease,
                                                licenseAcceptedAt: licenseAcceptedAt)
    }

    /// Deletes every file made by `makeWriter` that is still in `tmp/`.
    func cleanUp() {
        let ws = lock.withLock { () -> [HashingWriter] in defer { writers = [] }; return writers }
        for w in ws { w.abort() }
    }
}

/// Why a conversion could not start or finish (shown as the row's failure line).
public enum LocalConversionError: Error, Equatable, LocalizedError {
    case dependencyNotInCatalogue(String)
    case dependencyLicenseNotAccepted(String)
    case notRegistered(String)
    public var errorDescription: String? {
        switch self {
        case .dependencyNotInCatalogue(let id): "\(id) is needed first and is not in the model catalogue."
        case .dependencyLicenseNotAccepted(let id): "\(id) is needed first and its license has not been accepted: get \(id) from the list, then try again."
        case .notRegistered(let id): "The conversion finished without registering \(id)."
        }
    }
}

extension LocalConverter {
    /// The row facts as a catalogue entry (sizes = what lands in the store), so a conversion row follows the catalogue rules.
    var syntheticEntry: CatalogueEntry {
        var v: [String: CatalogueVariant] = [:]
        for variant in variants { v[variant.rawValue] = CatalogueVariant(estimatedBytes: producedBytes(for: variant)) }
        return CatalogueEntry(modelId: modelId, displayName: displayName, origin: .localConversion, license: license,
                              category: category, kind: kind, variants: v)
    }
}
