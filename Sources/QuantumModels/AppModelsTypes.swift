import Foundation
import QuantumStore

/// One row of the sheet: one requirement, or several requirements sharing a `group` (spec §3.3).
public struct ModelRow: Identifiable, Equatable, Sendable {
    /// The group name, else the model id.
    public var id: String
    public var title: String
    public var role: String?
    public var section: String
    public var sectionHint: String?
    public var modelIds: [String]
    /// True when any requirement is not optional ("Always needed": no remove action).
    public var isRequired: Bool
    /// License names of the row's models, distinct, in order.
    public var licenseNames: [String]
    /// The variants every model of the row offers (catalogue order q8, q6, q4, native). Empty until a catalogue is known.
    public var variants: [Variant]
    /// True when the only variant is `native`: shown as a tag, not as a segmented control.
    public var isFixed: Bool
    /// Catalogue bytes per variant (sum over the row's models).
    public var sizes: [Variant: Int64]
    /// The variant installed for this app (every model of the row required by this app at that variant, installed).
    public var installedVariant: Variant?
    /// Other suite apps holding a requirement on a model of the row.
    public var alsoUsedBy: [SuiteApp]
    /// The app's `recommend` answer for the row's first model.
    public var recommended: Variant?
    public var inCatalogue: Bool
    /// Members that offer several variants share none: the row is shown as an issue, never silently fixed.
    public var variantConflict: Bool = false
    /// A member is produced on this Mac by an app-registered `LocalConverter` (no catalogue download).
    public var isLocalConversion: Bool = false
    /// Bytes the converter downloads per variant (conversion rows only; `sizes` is what lands in the store).
    public var downloadSizes: [Variant: Int64] = [:]
    public var canRemove: Bool { installedVariant != nil && !isRequired }
}

public struct ModelSection: Identifiable, Equatable, Sendable {
    public var id: String { title }
    public var title: String
    public var hint: String?
    public var rows: [ModelRow]
}

/// Download progress of the row being installed.
public struct DownloadProgress: Equatable, Sendable {
    public var variant: Variant
    public var doneBytes: Int64
    public var totalBytes: Int64
    public var bytesPerSecond: Double
    /// The last file's SHA-256 is checked as it downloads; set once all bytes are in.
    public var verifying: Bool
    /// `.converting` while a `LocalConverter` converts (the sheet says "Converting…"); `.downloading` otherwise.
    public var phase: ConversionPhase
    public init(variant: Variant, doneBytes: Int64, totalBytes: Int64, bytesPerSecond: Double, verifying: Bool = false,
                phase: ConversionPhase = .downloading) {
        self.variant = variant; self.doneBytes = doneBytes; self.totalBytes = totalBytes
        self.bytesPerSecond = bytesPerSecond; self.verifying = verifying; self.phase = phase
    }
    public var fraction: Double { totalBytes > 0 ? min(1, Double(doneBytes) / Double(totalBytes)) : 0 }
    public var secondsLeft: Int? {
        bytesPerSecond > 0 ? Int((Double(max(0, totalBytes - doneBytes)) / bytesPerSecond).rounded(.up)) : nil
    }
}

public enum RowIssue: Equatable, Sendable {
    case notEnoughSpace(needed: Int64, free: Int64, volume: String)
    case notInCatalogue
    /// The row's multi-variant members share no variant.
    case noCommonVariant
    case failed(String)
}

public enum RowActivity: Equatable, Sendable {
    case downloading(DownloadProgress)
    case issue(RowIssue)
    /// The download of this variant was paused when the user quit the app; the partial files are kept and Get resumes there.
    case paused(Variant)
}

/// A download of one of the row's models that ANOTHER process (the Portal, another suite app) is running right now,
/// read from the store's in-progress records (spec §4.4). The row shows it instead of "Not installed" and does not
/// start the same download.
public struct ExternalDownload: Equatable, Sendable {
    public var appName: String
    public var bundleId: String
    public var modelId: String
    public var variant: Variant
    public var doneBytes: Int64
    public var totalBytes: Int64
    public var fraction: Double { totalBytes > 0 ? min(1, Double(doneBytes) / Double(totalBytes)) : 0 }

    public init(appName: String, bundleId: String, modelId: String, variant: Variant, doneBytes: Int64, totalBytes: Int64) {
        self.appName = appName; self.bundleId = bundleId; self.modelId = modelId; self.variant = variant
        self.doneBytes = doneBytes; self.totalBytes = totalBytes
    }

    init(_ r: DownloadRecord) {
        self.init(appName: Self.name(forBundleId: r.bundleId), bundleId: r.bundleId, modelId: r.modelId, variant: r.variant,
                  doneBytes: r.bytesDone, totalBytes: r.bytesTotal)
    }

    /// "Image Studio", "Portal", else the bundle id.
    public static func name(forBundleId id: String) -> String {
        if let a = SuiteApp.lookup(id) { return a.name }
        return id == "com.exalandru.portal" ? "Portal" : id
    }
}

public enum CatalogueReachability: Equatable, Sendable { case unknown, online, offline }

/// "Opened from a stage": the row to focus (a model id or a group) and why.
public struct ModelsFocus: Equatable, Sendable {
    public var target: String
    public var reason: String
    public init(target: String, reason: String) { self.target = target; self.reason = reason }
}

/// The license step: shown before any download of a click-through license that this Mac has not accepted yet.
public struct LicenseRequest: Equatable, Sendable {
    public var rowId: String
    public var modelId: String
    public var content: LicenseSheetContent
    /// The license file of the manifest, when it could be read (the text is not available offline).
    public var text: String?
    /// The publisher requires a Hugging Face sign-in (a download answered 401/403).
    public var needsHFSignIn: Bool
    public var hfSignedIn: Bool
}

/// What the remove dialog says and `confirmRemoval` does.
public struct RemovalPrompt: Equatable, Sendable {
    public var rowId: String
    public var title: String
    public var variant: Variant
    /// Other suite apps that keep the model: nothing is freed.
    public var stillUsedBy: [SuiteApp]
    /// Bytes deleted by removing it (0 when `stillUsedBy` is not empty).
    public var bytesFreed: Int64
    /// Bytes of shared files that stay because another installed model needs them (the SeedVR2 VAE).
    public var keptSharedBytes: Int64
    /// Jobs of this app that will ask for the model again (`jobsUsing` of the app).
    public var queuedJobs: Int
    /// Download size to get it back.
    public var downloadBytes: Int64
    public init(rowId: String, title: String, variant: Variant, stillUsedBy: [SuiteApp], bytesFreed: Int64,
                keptSharedBytes: Int64, queuedJobs: Int, downloadBytes: Int64) {
        self.rowId = rowId; self.title = title; self.variant = variant; self.stillUsedBy = stillUsedBy
        self.bytesFreed = bytesFreed; self.keptSharedBytes = keptSharedBytes; self.queuedJobs = queuedJobs
        self.downloadBytes = downloadBytes
    }
}

public struct RemovalResult: Equatable, Sendable {
    public var freedBytes: Int64
    public var stillUsedBy: [SuiteApp]
}

/// Values the gallery and previews set where a real store would need gigabytes of blobs. Never set by an app.
public struct PreviewOverrides: Sendable {
    public var usedBytes: Int64?
    public var freeBytes: Int64?
    public var download: (rowId: String, progress: DownloadProgress)?
    public var removal: RemovalPrompt?
    public var volumeName: String?
    public var storePath: String?
    public init(usedBytes: Int64? = nil, freeBytes: Int64? = nil,
                download: (rowId: String, progress: DownloadProgress)? = nil, removal: RemovalPrompt? = nil,
                volumeName: String? = nil, storePath: String? = nil) {
        self.usedBytes = usedBytes; self.freeBytes = freeBytes; self.download = download; self.removal = removal
        self.volumeName = volumeName; self.storePath = storePath
    }
}

public enum ModelsFormat {
    /// "2.84 GB" / "5 MB" (decimal, as the mockup).
    public static func bytes(_ b: Int64) -> String {
        if b >= 1_000_000_000_000 { return String(format: "%.2f TB", Double(b) / 1e12) }
        if b >= 1_000_000_000 { return String(format: "%.2f GB", Double(b) / 1e9) }
        return "\(max(1, Int((Double(b) / 1e6).rounded()))) MB"
    }
}
