import Foundation
import QuantumModels
import QuantumStore
import QuantumUI

/// The seven states of `models-sheet.html`, built on a temp store and an in-memory transport (no network).
enum ModelsState: String, CaseIterable, Identifiable {
    case list, needed, downloading, remove, removeLast = "remove-last", license, offline
    var id: String { rawValue }
    var title: String {
        switch self {
        case .list: "Models"
        case .needed: "Opened from a stage"
        case .downloading: "Downloading"
        case .remove: "Remove (shared)"
        case .removeLast: "Remove (last user)"
        case .license: "License to accept"
        case .offline: "Offline / not enough space"
        }
    }
}

@MainActor
enum ModelsFixtures {
    static let ltxLicense = """
    LTX-2 COMMUNITY LICENSE AGREEMENT

    1. Definitions […]

    2. License Grant
       Subject to the terms of this Agreement, Lightricks grants you a non-exclusive, worldwide, non-transferable, royalty-free license to use, reproduce, distribute […] the Model and Derivatives, provided that your annual revenue is below USD 10,000,000 […]

    3. Restrictions
       3.5 You may not transfer, sublicense or make the Model available to a third party except as expressly permitted […]

    4. Acceptable Use Policy […]
    """

    static func requirements() -> AppRequirements {
        let hone = "Real-ESRGAN general x4v3 + denoise variant"
        let hint = "install the ones your presets use · ★ = recommended for this Mac (96 GB)"
        func seed(_ id: String, _ role: String) -> AppRequirement {
            AppRequirement(modelId: id, minRelease: 1, defaultVariant: .q8, optional: true, section: "SeedVR2", sectionHint: hint, role: role)
        }
        return AppRequirements(models: [
            AppRequirement(modelId: "realesr-general-x4v3", minRelease: 1, defaultVariant: .native, optional: false,
                           section: "Needed by every job", group: "Hone 1.0", role: hone),
            AppRequirement(modelId: "realesr-general-wdn-x4v3", minRelease: 1, defaultVariant: .native, optional: false,
                           section: "Needed by every job", group: "Hone 1.0", role: hone),
            seed("seedvr2-3b", "Balanced presets"), seed("seedvr2-7b", "no sharpening fine-tune"), seed("seedvr2-7b-sharp", "Detail presets"),
        ])
    }

    static func lic(_ id: String, _ name: String) -> License {
        License(id: id, name: name, acceptance: .none, contentFilter: .none)
    }

    /// Builds the catalogue (sizes of seq 13, as the mockup) and blobs on `transport`.
    static func catalogue(_ transport: MemoryTransport) throws -> MemoryCatalogue {
        let cat = MemoryCatalogue(transport: transport)
        func blob(_ n: Int, _ seed: UInt8) -> Data { MemoryCatalogue.pattern(n, seed: seed) }
        func native(_ id: String, _ name: String, bytes: Int64, seed: UInt8) throws {
            try cat.add(modelId: id, displayName: name, license: lic("bsd-3-clause", "BSD-3-Clause"), category: "upscaling", variants: [
                .init(variant: .native, files: [.init(remote: "\(id)/w.bin", logical: "w.bin", component: "model", data: blob(2_000, seed))], catalogueBytes: bytes)])
        }
        try native("realesr-general-x4v3", "Real-ESRGAN general x4v3", bytes: 2_437_367, seed: 1)
        try native("realesr-general-wdn-x4v3", "Real-ESRGAN general wdn x4v3", bytes: 2_437_383, seed: 2)
        func seedvr(_ id: String, _ name: String, _ sizes: [Variant: Int64], seed: UInt8) throws {
            try cat.add(modelId: id, displayName: name, license: lic("apache-2.0", "Apache-2.0"), category: "upscaling",
                        variants: [.q8, .q6, .q4].map { v in
                .init(variant: v, files: [
                    .init(remote: "\(id)/\(v.rawValue)/dit.bin", logical: "dit.bin", component: "transformer", data: blob(3_000, seed &+ UInt8(v == .q8 ? 0 : v == .q6 ? 10 : 20))),
                    .init(remote: "shared/vae.bin", logical: "vae.bin", component: "vae", data: blob(1_000, 99)),
                ], catalogueBytes: sizes[v])
            })
        }
        try seedvr("seedvr2-3b", "SeedVR2 3B", [.q8: 4_160_000_000, .q6: 3_330_000_000, .q4: 2_500_000_000], seed: 3)
        try seedvr("seedvr2-7b", "SeedVR2 7B", [.q8: 9_340_000_000, .q6: 7_300_000_000, .q4: 5_260_000_000], seed: 4)
        try seedvr("seedvr2-7b-sharp", "SeedVR2 7B Sharp", [.q8: 9_340_000_000, .q6: 7_300_000_000, .q4: 5_260_000_000], seed: 5)
        try cat.add(modelId: "ltx-2.5", displayName: "LTX-2.5", license: License(
            id: "ltx-2-community", name: "LTX-2 Community License", file: "LICENSE", acceptance: .clickThrough,
            restrictions: ["revenue"], label: "Free below USD 10 M annual revenue.", contentFilter: .none), category: "video",
                    variants: [(Variant.q8, Int64(41_000_000_000)), (.q6, 36_000_000_000), (.q4, 27_400_000_000)].map { v, b in
            .init(variant: v, files: [
                .init(remote: "ltx/\(v.rawValue)/dit.bin", logical: "dit.bin", component: "transformer", data: blob(3_000, 7 &+ UInt8(b % 50))),
                .init(remote: "ltx/LICENSE", logical: "LICENSE", component: nil, data: Data(ltxLicense.utf8)),
            ], catalogueBytes: b)
        })
        try cat.publish()
        return cat
    }

    static func tempRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("quantum-gallery-\(UUID().uuidString)", isDirectory: true)
    }

    /// The controller for one state of the mockup.
    static func make(_ state: ModelsState) async throws -> AppModels {
        let transport = MemoryTransport()
        let cat = try catalogue(transport)
        let store = ModelStore(layout: StoreLayout(root: tempRoot()), bundleId: "com.exalandru.qvu")
        try await store.open()
        _ = try await CatalogueClient().refresh(store: store, transport: transport)
        let yes: @Sendable (LicensePrompt) async -> Bool = { _ in true }
        func install(_ id: String, _ v: Variant, app: String) async throws {
            let e = cat.entries.first { $0.modelId == id }!
            _ = try await store.install(entry: e, variant: v, app: app, minRelease: 1, transport: transport, acceptLicense: yes)
        }
        let isLicense = state == .license
        let appKey = isLicense ? SuiteApp.qfm.bundleId : SuiteApp.qvu.bundleId
        if !isLicense {
            try await install("realesr-general-x4v3", .native, app: appKey)
            try await install("realesr-general-wdn-x4v3", .native, app: appKey)
            try await install("seedvr2-3b", .q8, app: appKey)
            try await install("seedvr2-3b", .q8, app: SuiteApp.qiu.bundleId)
            if state == .removeLast { try await install("seedvr2-7b-sharp", .q6, app: appKey) }
        }
        let models = AppModels(
            app: isLicense ? .qfm : .qvu,
            requirements: isLicense
                ? AppRequirements(models: [AppRequirement(modelId: "ltx-2.5", minRelease: 1, defaultVariant: .q6, optional: true, section: "LTX", role: "Video generation")])
                : requirements(),
            store: store, transport: transport,
            recommend: { e in e.modelId.hasPrefix("seedvr2") || e.modelId == "ltx-2.5" ? .q6 : nil },
            freeSpace: { _ in 1_210_000_000_000 },
            jobsUsing: { ids in ids.contains("seedvr2-7b-sharp") ? 1 : 0 },
            hfGate: { $0.modelId == "ltx-2.5" })
        await models.start()
        let preview = PreviewOverrides(usedBytes: isLicense ? 0 : (state == .removeLast ? 11_460_000_000 : 4_160_000_000), freeBytes: 1_210_000_000_000,
                                       volumeName: "Assets", storePath: "$QUANTUM_DEV_DATA/QuantumStore")
        models.preview = preview
        switch state {
        case .list: break
        case .needed:
            models.applyFocus(ModelsFocus(target: "seedvr2-7b-sharp",
                reason: "The Detail preset uses SeedVR2 7B Sharp. Get it to render this tab; the job can wait in the queue meanwhile."))
        case .downloading:
            models.preview?.download = ("seedvr2-7b-sharp", DownloadProgress(variant: .q6, doneBytes: 2_840_000_000, totalBytes: 7_300_000_000, bytesPerSecond: 412e6))
        case .remove:
            models.requestRemoval("seedvr2-3b")
        case .removeLast:
            models.preview?.removal = RemovalPrompt(rowId: "seedvr2-7b-sharp", title: "SeedVR2 7B Sharp", variant: .q6, stillUsedBy: [],
                                                    bytesFreed: 6_800_000_000, keptSharedBytes: 500_000_000, queuedJobs: 1, downloadBytes: 7_300_000_000)
            models.requestRemoval("seedvr2-7b-sharp")
        case .license:
            models.get("ltx-2.5")
            for _ in 0..<50 where models.licenseRequest == nil { try? await Task.sleep(for: .milliseconds(50)) }
        case .offline:
            models.applyFocus(ModelsFocus(target: "seedvr2-7b-sharp", reason: ""))
            models.select("seedvr2-7b-sharp", .q8)
            models.preview?.freeBytes = 6_100_000_000
            models.get("seedvr2-7b-sharp")           // not enough space (9.34 GB needed, 6.1 GB free)
            transport.offline = true
            await models.refreshCatalogue()           // unreachable: cached catalogue stays, Get disabled
        }
        return models
    }
}
