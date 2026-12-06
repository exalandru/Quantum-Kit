import Darwin
import Foundation
import QuantumStore

/// An app that requires a model: the requirement key stored in `installs.json` and its minimum release.
public struct AppHolder: Sendable, Hashable {
    public var app: String
    public var minRelease: Int
    public init(app: String, minRelease: Int) { self.app = app; self.minRelease = minRelease }
}

public enum ModelOpsError: Error, Equatable, Sendable {
    case notInstalled(String)
    case noVariantInstalled(String)
}

/// Everything the confirmation sheet states and `remove` executes (decision D-c).
public struct RemovalPlan: Sendable, Hashable {
    public var modelId: String
    public var variants: [Variant]
    /// Requirements to delete (every app holding one on an installed variant of the model).
    public var requirements: [InstallRequirement]
    /// Display names of the apps whose apps.json list the model.
    public var appNames: [String]
    public var bytesFreed: Int64

    public init(modelId: String, variants: [Variant], requirements: [InstallRequirement], appNames: [String], bytesFreed: Int64) {
        self.modelId = modelId; self.variants = variants; self.requirements = requirements
        self.appNames = appNames; self.bytesFreed = bytesFreed
    }

    public static func make(modelId: String, installs: Installs, installed: [InstalledBlobs], appNames: [String]) -> RemovalPlan? {
        let mine = installed.filter { $0.modelId == modelId }
        guard !mine.isEmpty else { return nil }
        let variants = mine.map(\.variant)
        let keys = Set(variants.map { ModelKey(modelId: modelId, variant: $0) })
        let reqs = installs.requirements.filter { $0.modelId == modelId && variants.contains($0.variant) }
        return RemovalPlan(modelId: modelId, variants: variants, requirements: reqs, appNames: appNames,
                           bytesFreed: StorageMath.bytesFreed(removing: keys, installed: installed))
    }

    /// "A and B use this model" / "A, B and C use this model" / "No app lists this model".
    public var usageSentence: String {
        switch appNames.count {
        case 0: return "No app lists this model."
        case 1: return "\(appNames[0]) uses this model."
        default: return "\(appNames.dropLast().joined(separator: ", ")) and \(appNames.last!) use this model."
        }
    }
}

public struct RemovalOutcome: Sendable, Equatable {
    public var gc: GCReport
    public var plannedBytes: Int64
    /// Bundle ids of other live processes whose lease may be keeping blobs (empty when everything planned was freed).
    public var heldBy: [String]
    public init(gc: GCReport, plannedBytes: Int64, heldBy: [String]) { self.gc = gc; self.plannedBytes = plannedBytes; self.heldBy = heldBy }
}

public enum GetOutcome: Sendable, Equatable { case installed, declined }

public enum ModelOperations {
    /// One install (download), then the same requirement for every other holder (already-installed path).
    public static func get(
        store: ModelStore, entry: CatalogueEntry, variant: Variant, holders: [AppHolder],
        transport: any BlobTransport, acceptLicense: @escaping @Sendable (LicensePrompt) async -> Bool,
        progress: (@Sendable (InstallProgress) -> Void)? = nil
    ) async throws -> GetOutcome {
        for h in holders {
            do {
                _ = try await store.install(entry: entry, variant: variant, app: h.app, minRelease: h.minRelease,
                                            transport: transport, acceptLicense: acceptLicense, progress: progress)
            } catch StoreError.licenseDeclined {
                return .declined
            }
        }
        return .installed
    }

    /// Installs `to` for every app holding `from`, then removes the old requirements, then GC (decision D-d).
    /// A failure or cancellation before the new variant is installed leaves the old one untouched.
    public static func changeVariant(
        store: ModelStore, entry: CatalogueEntry, from: Variant, to: Variant,
        transport: any BlobTransport, acceptLicense: @escaping @Sendable (LicensePrompt) async -> Bool,
        progress: (@Sendable (InstallProgress) -> Void)? = nil
    ) async throws -> (outcome: GetOutcome, gc: GCReport?) {
        let installs = try await store.installs()
        let holders = installs.requirements
            .filter { $0.modelId == entry.modelId && $0.variant == from }
            .map { AppHolder(app: $0.app, minRelease: $0.minRelease) }
        guard !holders.isEmpty else { throw ModelOpsError.noVariantInstalled(entry.modelId) }
        let outcome = try await get(store: store, entry: entry, variant: to, holders: holders, transport: transport,
                                    acceptLicense: acceptLicense, progress: progress)
        guard outcome == .installed else { return (outcome, nil) }
        for h in holders { try await store.removeRequirement(app: h.app, modelId: entry.modelId, variant: from) }
        return (.installed, try await store.collectGarbage())
    }

    /// Removes the requirements of the plan, then collects garbage.
    public static func remove(store: ModelStore, plan: RemovalPlan) async throws -> RemovalOutcome {
        for r in plan.requirements { try await store.removeRequirement(app: r.app, modelId: r.modelId, variant: r.variant) }
        let gc = try await store.collectGarbage()
        var held: [String] = []
        if gc.removedBlobBytes < plan.bytesFreed { held = LeaseScan.foreignHolders(layout: store.layout) }
        return RemovalOutcome(gc: gc, plannedBytes: plan.bytesFreed, heldBy: held)
    }
}

public enum LeaseScan {
    /// Bundle ids of OTHER running processes that hold a lease (models in use or an install in flight).
    public static func foreignHolders(layout: StoreLayout, ownPid: Int32 = getpid()) -> [String] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: layout.leasesDir.path)) ?? []).sorted()
        var out: [String] = []
        for name in names where name.hasSuffix(".json") {
            let url = layout.leasesDir.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url), let lease = try? Lease.decode(from: data),
                  lease.pid > 0, lease.pid <= Int(Int32.max), Int32(lease.pid) != ownPid,
                  !lease.manifests.isEmpty || !lease.installDigests.isEmpty,
                  kill(Int32(lease.pid), 0) == 0 || errno == EPERM
            else { continue }
            if !out.contains(lease.bundleId) { out.append(lease.bundleId) }
        }
        return out
    }
}
