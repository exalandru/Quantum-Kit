import Foundation

/// Typed errors of the on-disk layer.
public enum StoreError: Error, Equatable, Sendable {
    /// Size or SHA-256 of a file does not match what was expected.
    case integrity(String)
    /// A POSIX call failed.
    case io(errno: Int32, path: String)
    /// A metadata file exists but cannot be decoded.
    case corrupt(path: String)
    /// A blob digest is not 64 lowercase hex characters.
    case invalidDigest(String)
    /// The origin cannot be installed through `ModelStore.install` (`local-conversion`).
    case notInstallable(Origin)
    /// The user declined the click-through license; nothing was written.
    case licenseDeclined
    /// A transport answered with an unexpected HTTP status.
    case http(Int)
    /// The catalogue entry has no manifest reference for the requested variant.
    case noManifest(Variant)
    /// The fetched manifest disagrees with the catalogue entry (field name and detail).
    case manifestMismatch(String)
    /// Fetched manifest bytes are not canonical JSON (spec §2.3).
    case notCanonical
    /// A different manifest is already installed for the same (modelId, variant, release).
    case releaseConflict(modelId: String, variant: Variant, release: Int)
    /// The app has no requirement for (modelId, variant).
    case notRequired(app: String, modelId: String, variant: Variant)
    /// No installed release of (modelId, variant) is ≥ the required `minRelease`.
    case notInstalled(modelId: String, variant: Variant, minRelease: Int)
    /// The logical path is not a file of the resolved manifest.
    case unknownPath(String)
    /// A `from` component names a model/variant/release that is not installed.
    case missingDependency(String)
    /// A lease file of a running process cannot be decoded (e.g. a newer lease schema): GC refuses to
    /// delete anything, since what that lease protects is unknown (fail closed).
    case unreadableLease(path: String)
    /// The blob root (relocated, e.g. an external volume) cannot be reached; `volume` is its last known name.
    case storeOffline(volume: String)
    /// A live process has blobs of an install in progress; the blobs cannot be relocated now.
    case busy
    /// The fetched catalogue has a lower `sequence` than the last accepted one.
    case catalogueRollback(have: Int, got: Int)
    /// The fetched catalogue has the accepted `sequence` but different bytes.
    case catalogueConflict
    /// The App Group container is unavailable (entitlement missing).
    case noAppGroup(String)
    /// Another live process (`bundleId`) is already downloading this (model, variant); no duplicate download starts.
    case downloadInProgress(bundleId: String)
}

extension StoreError {
    static func last(_ path: String) -> StoreError { .io(errno: errno, path: path) }
}
