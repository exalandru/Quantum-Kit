import AppKit
import Foundation
import Observation
import QuantumStore
import QuantumUI
import SwiftUI

/// The model controller every suite app uses. It joins the app's bundled `quantum-requirements.json` with the shared store
/// (`installs.json`, the cached catalogue) and exposes what the Models sheet shows and does: rows grouped per spec §3.3,
/// per-row state, catalogue reachability, free space, install / switch / cancel / remove, the click-through license step,
/// the Hugging Face sign-in hook, and `acquire` (model files under store leases for a job).
@MainActor @Observable
public final class AppModels {
    public let app: SuiteApp
    /// The key this app's requirements are recorded under in `installs.json` (`com.exalandru.<id>`, as the Portal writes them).
    public let requirementKey: String
    public let requirements: AppRequirements
    public let store: ModelStore
    public let transport: any BlobTransport
    public let catalogueClient: CatalogueClient
    public let hfCache: HFTokenCache

    @ObservationIgnored private let recommend: @Sendable (CatalogueEntry) -> Variant?
    @ObservationIgnored private let freeSpace: @Sendable (URL) -> Int64
    @ObservationIgnored private let jobsUsing: @MainActor ([String]) -> Int
    @ObservationIgnored private let hfTokens: HFTokenStore?
    @ObservationIgnored private let hfGate: @Sendable (CatalogueEntry) -> Bool
    @ObservationIgnored private let family: (@MainActor (ModelRow) -> Color)?
    /// App-provided installers of models produced on this Mac, by model id (first registration of an id wins).
    @ObservationIgnored private let converters: [String: any LocalConverter]
    @ObservationIgnored private var installTask: Task<Void, Never>?
    /// Rows whose variant the user picked: a reload keeps their choice, the others follow installed → recommended → default.
    @ObservationIgnored private var chosenByUser: Set<String> = []
    /// Watches the store for changes made by other processes (`StoreChanges`); started by `start()`.
    @ObservationIgnored private var changeObserver: StoreChangeObserver?
    @ObservationIgnored private var reloading = false
    @ObservationIgnored private var reloadAgain = false
    @ObservationIgnored private var foreignDownloads: [DownloadRecord] = []
    /// The last catalogue refresh ended in `updateRequired`: a reload keeps `updateReason` until a refresh succeeds.
    @ObservationIgnored private var catalogueRefreshWasRefused = false
    /// What the running install is for, so a quit can record it as paused.
    @ObservationIgnored private var runningInstall: PausedDownload?
    /// Called on the main actor after a reload that another process's change triggered (`observeStore`). An app that keeps
    /// a cache derived from the store beyond `rows` (QMC's installed ids, QIS's installed LTX files) refreshes it here.
    @ObservationIgnored public var onExternalChange: (@MainActor () async -> Void)?
    /// Test seam for the debounce of `StoreChanges.observe`.
    @ObservationIgnored public var changeDebounce: TimeInterval = 0.3

    // Store state as of the last `reload()`.
    @ObservationIgnored private var installs = Installs(requirements: [], installed: [])
    @ObservationIgnored private var blobs: [InstalledBlobs] = []
    public private(set) var catalogue: Catalogue?

    public private(set) var sections: [ModelSection] = []
    public var rows: [ModelRow] { sections.flatMap(\.rows) }
    /// The variant chosen per row (segmented control).
    public var selection: [String: Variant] = [:]
    public private(set) var activities: [String: RowActivity] = [:]
    /// Rows whose model another process is downloading right now (store `downloads/` records), by row id.
    public private(set) var externalDownloads: [String: ExternalDownload] = [:]
    public private(set) var reachability: CatalogueReachability = .unknown
    public private(set) var catalogueError: String?
    /// Entries of the catalogue this app cannot fully understand (a newer writer's), left out of the rows: the sheet says
    /// "N models need a newer version of <app>".
    public private(set) var skippedModelCount = 0
    /// Why Get is off although the network is fine: the catalogue or the store needs a newer version of this app.
    public private(set) var updateReason: UpdateReason?
    /// True while the catalogue or the store needs a newer version of this app (distinct from offline).
    public var updateRequired: Bool { updateReason != nil }
    /// The sentence for `updateRequired`: cause, then what to do.
    public var updateRequiredText: String? { updateReason.map { Self.updateText($0, appName: app.name) } }
    /// "N models need a newer version of <app>.", nil when nothing was left out.
    public var newerVersionNotice: String? { Self.newerVersionLine(count: skippedModelCount, appName: app.name) }
    public private(set) var volumeName = "disk"
    public private(set) var freeBytes: Int64 = 0
    public private(set) var usedBytes: Int64 = 0
    public private(set) var hfSignedIn = false
    public var focus: ModelsFocus?
    public private(set) var licenseRequest: LicenseRequest?
    public private(set) var removalPrompt: RemovalPrompt?
    /// Gallery / previews only.
    public var preview: PreviewOverrides?
    /// Called with the row's model ids BEFORE this controller removes requirements and collects garbage (Remove, and the
    /// old variant's drop at the end of a Switch). The app uses it to let go of weights it still holds open (a warm engine),
    /// so the blobs are not deleted under it. Awaited: removal continues once it returns.
    @ObservationIgnored public var willRelease: (@MainActor (_ modelIds: [String]) async -> Void)?

    public var storePath: String { preview?.storePath ?? store.layout.root.path }
    public var effectiveVolumeName: String { preview?.volumeName ?? volumeName }
    public var isInstalling: Bool { installTask != nil }
    /// Get / Switch are available only while the catalogue is not known to be unreachable.
    public var canDownload: Bool { reachability != .offline && !updateRequired }
    public var effectiveUsedBytes: Int64 { preview?.usedBytes ?? usedBytes }
    public var effectiveFreeBytes: Int64 { preview?.freeBytes ?? freeBytes }

    public init(
        app: SuiteApp,
        requirementKey: String? = nil,
        requirements: AppRequirements,
        store: ModelStore,
        transport: any BlobTransport,
        catalogueClient: CatalogueClient = CatalogueClient(),
        recommend: @escaping @Sendable (CatalogueEntry) -> Variant? = { _ in nil },
        freeSpace: @escaping @Sendable (URL) -> Int64 = { VolumeInfo.read(at: AppModels.existingAncestor($0)).freeBytes ?? 0 },
        jobsUsing: @escaping @MainActor ([String]) -> Int = { _ in 0 },
        hfGate: @escaping @Sendable (CatalogueEntry) -> Bool = { _ in false },
        hfCache: HFTokenCache = HFTokenCache(),
        hfTokens: HFTokenStore? = nil,
        familyColor: (@MainActor (ModelRow) -> Color)? = nil,
        localConverters: [any LocalConverter] = []
    ) {
        self.app = app
        self.requirementKey = requirementKey ?? app.bundleId
        self.requirements = requirements
        self.store = store; self.transport = transport; self.catalogueClient = catalogueClient
        self.recommend = recommend; self.freeSpace = freeSpace; self.jobsUsing = jobsUsing
        self.hfCache = hfCache; self.hfTokens = hfTokens; self.hfGate = hfGate; self.family = familyColor
        self.converters = Dictionary(localConverters.map { ($0.modelId, $0) }, uniquingKeysWith: { first, _ in first })
        if let hfTokens, hfCache.token == nil { hfCache.token = hfTokens.read() }
        hfSignedIn = hfCache.token != nil
        rebuild()
    }

    public nonisolated static func existingAncestor(_ u: URL) -> URL {
        var c = u
        while !FileManager.default.fileExists(atPath: c.path), c.pathComponents.count > 1 { c.deleteLastPathComponent() }
        return c
    }

    /// Colour of the row's thin bar (model family). Default: muted for always-needed rows, the app's colour otherwise.
    public func familyColor(_ row: ModelRow) -> Color {
        family?(row) ?? (row.isRequired ? Theme.muted : app.color)
    }

    // MARK: - Loading

    /// Opens the store, reads the cached catalogue and state, then tries to refresh the catalogue.
    public func start() async {
        try? await store.open()
        observeStore()
        await reload()
        offerPausedDownloads()
        await refreshCatalogue()
    }

    /// Reloads (debounced, on the main actor) whenever another process changes the store: an install, a removal or a
    /// switch made in the Portal or another app, a download starting or ending. Idempotent.
    public func observeStore() {
        guard changeObserver == nil else { return }
        changeObserver = StoreChanges.observe(root: store.layout.root, debounce: changeDebounce) { [weak self] in
            self?.scheduleReload()
        }
    }

    /// Runs `reload()`; changes that arrive while it runs cause one more run afterwards (never two at once).
    public func scheduleReload() {
        if reloading { reloadAgain = true; return }
        reloading = true
        Task { [weak self] in
            guard let self else { return }
            repeat {
                self.reloadAgain = false
                await self.reload()
                await self.onExternalChange?()
            } while self.reloadAgain
            self.reloading = false
        }
    }

    /// Downloads this app paused at its last quit: each row says so and offers Resume (`get`).
    private func offerPausedDownloads() {
        for p in store.takePausedDownloads() {
            guard let row = rows.first(where: { $0.modelIds.contains(p.modelId) }), row.installedVariant != p.variant,
                  activities[row.id] == nil else { continue }
            activities[row.id] = .paused(p.variant)
            selection[row.id] = p.variant
            chosenByUser.insert(row.id)
        }
    }

    /// Re-reads `installs.json`, the cached catalogue, the installed manifests and free space.
    public func reload() async {
        await store.refreshBlobRoot()  // the live blob root: another app may have moved the blobs
        var needsUpdate: UpdateReason?
        do { installs = try await store.installs() } catch {
            installs = Installs(requirements: [], installed: [])
            if case StoreError.updateRequired(let reason) = error { needsUpdate = reason }
        }
        do { catalogue = try await catalogueClient.cached(store: store) ?? catalogue } catch {
            if case StoreError.updateRequired(let reason) = error { needsUpdate = needsUpdate ?? reason }
        }
        if let needsUpdate { updateReason = needsUpdate } else if !catalogueRefreshWasRefused { updateReason = nil }
        skippedModelCount = catalogue?.skippedEntryCount ?? 0
        let layout = store.layout
        blobs = InstalledBlobs.load(layout: layout, installs: installs)
        foreignDownloads = store.activeDownloads(excludingOwn: true)
        let volume = Self.blobVolume(layout: layout, freeSpace: freeSpace,
                                     volumeName: { VolumeInfo.read(at: AppModels.existingAncestor($0)).name })
        freeBytes = volume.free
        volumeName = volume.name
        rebuild()
    }

    /// Free bytes and name of the volume holding the BLOBS (`layout.blobRoot`), not the metadata root: after a Move Store the
    /// two differ. `freeSpace` and `volumeName` are asked about the blob root and about nothing else.
    nonisolated static func blobVolume(layout: StoreLayout, freeSpace: (URL) -> Int64, volumeName: (URL) -> String?) -> (free: Int64, name: String) {
        (StoreVolume.freeBytes(layout: layout, freeSpace: { freeSpace($0) }) ?? 0, StoreVolume.name(layout: layout, volumeName: volumeName) ?? "disk")
    }

    /// Fetches the catalogue (rollback-protected by the store). On failure the cached catalogue stays and Get is disabled.
    public func refreshCatalogue() async {
        do {
            catalogue = try await catalogueClient.refresh(store: store, transport: transport)
            reachability = .online; catalogueError = nil
            catalogueRefreshWasRefused = false
        } catch is CancellationError {
            return
        } catch StoreError.updateRequired(let reason) {
            // The server answered and the data is fine: this app is too old for it. Not offline, not corrupt.
            reachability = .online; updateReason = reason; catalogueRefreshWasRefused = true
            catalogueError = Self.updateText(reason, appName: app.name)
        } catch {
            reachability = .offline; catalogueError = Self.describe(error, appName: app.name, context: .catalogue)
            catalogueRefreshWasRefused = false
        }
        await reload()
    }

    // MARK: - Rows

    private static let variantOrder: [Variant] = [.q8, .q6, .q4, .native]

    private func catalogueEntry(_ modelId: String) -> CatalogueEntry? { catalogue?.models.first { $0.modelId == modelId } }
    /// The row facts of a model: its converter's (a conversion row), else the catalogue's.
    private func entry(_ modelId: String) -> CatalogueEntry? { converters[modelId]?.syntheticEntry ?? catalogueEntry(modelId) }

    /// The variant a member of a row is installed / resolved at when the row's variant is `rowVariant`: a member that offers
    /// a single variant always uses it; any other follows the row.
    static func memberVariant(_ e: CatalogueEntry?, _ rowVariant: Variant) -> Variant {
        guard let e, e.variants.count == 1, let only = e.variants.keys.first.flatMap({ Variant(rawValue: $0) }) else { return rowVariant }
        return only
    }
    func memberVariant(_ modelId: String, _ rowVariant: Variant) -> Variant { Self.memberVariant(entry(modelId), rowVariant) }

    private func rebuild() {
        var order: [String] = []
        var rowOrder: [String] = []
        var rowReqs: [String: [AppRequirement]] = [:]
        for r in requirements.models {
            let id = r.group ?? r.modelId
            if rowReqs[id] == nil { rowOrder.append(id) }
            rowReqs[id, default: []].append(r)
        }
        var built: [ModelRow] = []
        for id in rowOrder {
            let reqs = rowReqs[id]!
            let entries = reqs.compactMap { entry($0.modelId) }
            let complete = entries.count == reqs.count
            var variants: [Variant] = []
            var sizes: [Variant: Int64] = [:]
            var conflict = false
            if complete, !entries.isEmpty {
                // Choices = variants of the members that have more than one (intersection); single-variant members follow.
                let multi = entries.filter { $0.variants.count > 1 }
                let basis = multi.isEmpty ? entries : multi
                variants = Self.variantOrder.filter { v in basis.allSatisfy { $0.variants[v.rawValue] != nil } }
                conflict = variants.isEmpty
                for v in variants {
                    let parts = entries.compactMap { e in
                        e.variants[Self.memberVariant(e, v).rawValue].flatMap { $0.totalBytes ?? $0.estimatedBytes }
                    }
                    if parts.count == entries.count { sizes[v] = parts.reduce(0, +) }
                }
            }
            let installCandidates = complete && !entries.isEmpty ? variants : Self.variantOrder
            let installedVariant = installCandidates.first { v in
                reqs.allSatisfy { r in isInstalledForApp(r.modelId, memberVariant(r.modelId, v), minRelease: r.minRelease) }
            }
            let others = otherApps(modelIds: reqs.map(\.modelId))
            var names: [String] = []
            for e in entries { let n = e.license.name ?? e.license.id; if !names.contains(n) { names.append(n) } }
            let title = reqs.count > 1 ? (reqs[0].group ?? reqs[0].modelId) : (entries.first?.displayName ?? reqs[0].group ?? reqs[0].modelId)
            let required = reqs.contains { !$0.optional }
            let converted = reqs.filter { converters[$0.modelId] != nil }
            var downloads: [Variant: Int64] = [:]
            if !converted.isEmpty {
                for v in variants {
                    downloads[v] = converted.reduce(0) { $0 + (converters[$1.modelId]?.downloadBytes(for: Self.memberVariant(entry($1.modelId), v)) ?? 0) }
                }
            }
            let rec = entries.first.flatMap { recommend($0) }.flatMap { variants.contains($0) ? $0 : nil }
            let section = reqs.compactMap(\.section).first ?? (required ? "Required models" : "Optional models")
            built.append(ModelRow(
                id: id, title: title, role: reqs.compactMap(\.role).first, section: section,
                sectionHint: reqs.compactMap(\.sectionHint).first, modelIds: reqs.map(\.modelId), isRequired: required,
                licenseNames: names, variants: variants, isFixed: variants == [.native], sizes: sizes,
                installedVariant: installedVariant, alsoUsedBy: others, recommended: rec, inCatalogue: complete,
                variantConflict: conflict, isLocalConversion: !converted.isEmpty, downloadSizes: downloads))
            if conflict { activities[id] = .issue(.noCommonVariant) }
            else if case .issue(.noCommonVariant)? = activities[id] { activities[id] = nil }
            // Selection: keep a valid choice, else installed → recommended → default → first offered.
            let lead = reqs.first { r in entry(r.modelId).map { $0.variants.count > 1 } ?? false } ?? reqs[0]
            let offered = variants.isEmpty ? [lead.defaultVariant] : variants
            if !chosenByUser.contains(id) || selection[id] == nil || !offered.contains(selection[id]!) {
                selection[id] = installedVariant ?? rec ?? (offered.contains(lead.defaultVariant) ? lead.defaultVariant : offered[0])
            }
        }
        for r in built where !order.contains(r.section) { order.append(r.section) }
        let newSections = order.map { s in
            let rs = built.filter { $0.section == s }
            return ModelSection(title: s, hint: rs.compactMap(\.sectionHint).first, rows: rs)
        }
        if newSections != sections { sections = newSections }
        var external: [String: ExternalDownload] = [:]
        for r in built {
            if let d = foreignDownloads.first(where: { r.modelIds.contains($0.modelId) }) { external[r.id] = ExternalDownload(d) }
        }
        if external != externalDownloads { externalDownloads = external }
        usedBytes = computeUsedBytes()
        if let f = focus { applyFocus(f) }
    }

    private func isInstalledForApp(_ modelId: String, _ v: Variant, minRelease: Int) -> Bool {
        guard installs.requirements.contains(where: { $0.app == requirementKey && $0.modelId == modelId && $0.variant == v }) else { return false }
        return installs.installed.contains { $0.modelId == modelId && $0.variant == v && $0.release >= minRelease }
    }

    private func isOwnKey(_ key: String) -> Bool { key == requirementKey || SuiteApp.lookup(key)?.id == app.id }

    private func otherApps(modelIds: [String]) -> [SuiteApp] {
        var out: [SuiteApp] = []
        for r in installs.requirements where modelIds.contains(r.modelId) && !isOwnKey(r.app) {
            if let a = SuiteApp.lookup(r.app), !out.contains(a) { out.append(a) }
        }
        return out
    }

    private func computeUsedBytes() -> Int64 {
        var distinct: [String: Int64] = [:]
        for r in installs.requirements where r.app == requirementKey {
            guard let e = installs.installed.filter({ $0.modelId == r.modelId && $0.variant == r.variant && $0.release >= r.minRelease })
                .max(by: { $0.release < $1.release }) else { continue }
            if let b = blobs.first(where: { $0.modelId == e.modelId && $0.variant == e.variant && $0.release == e.release }) {
                distinct.merge(b.blobs) { a, _ in a }
            }
        }
        return distinct.values.reduce(0, +)
    }

    public func row(_ id: String) -> ModelRow? { rows.first { $0.id == id } }

    public func select(_ rowId: String, _ variant: Variant) {
        guard let r = row(rowId), r.variants.contains(variant) else { return }
        selection[rowId] = variant
        chosenByUser.insert(rowId)
    }

    /// Sheet opened from a stage or job that misses a model: the row is focused, its recommended variant preselected.
    public func applyFocus(_ f: ModelsFocus) {
        focus = f
        guard let r = rows.first(where: { $0.id == f.target || $0.modelIds.contains(f.target) }) else { return }
        if r.installedVariant == nil, !chosenByUser.contains(r.id), let rec = r.recommended { selection[r.id] = rec }
    }

    public var focusedRowId: String? {
        focus.flatMap { f in rows.first { $0.id == f.target || $0.modelIds.contains(f.target) }?.id }
    }

    /// What the primary button of a row does for the chosen variant.
    public enum RowAction: Equatable, Sendable { case get, switchTo(Variant), installed }
    public func action(for row: ModelRow) -> RowAction {
        let v = selection[row.id] ?? row.variants.first ?? .native
        guard let inst = row.installedVariant else { return .get }
        return inst == v ? .installed : .switchTo(v)
    }

    // MARK: - Install / switch / cancel

    private func isInstalledAnywhere(_ id: String, _ v: Variant, minRelease: Int) -> Bool {
        installs.installed.contains { $0.modelId == id && $0.variant == v && $0.release >= minRelease }
    }

    /// Bytes still to move over the network for the row at `v` (the progress total): catalogue downloads, a converter's
    /// download and the catalogue models it needs first.
    private func transferBytes(_ row: ModelRow, _ v: Variant) -> Int64 {
        row.modelIds.reduce(0) { sum, id in
            let minRel = requirements.models.first { $0.modelId == id }?.minRelease ?? 1
            let mv = memberVariant(id, v)
            if isInstalledAnywhere(id, mv, minRelease: minRel) { return sum }
            if let c = converters[id] { return sum + c.downloadBytes(for: mv) + missingDependencyBytes(c, mv) }
            return sum + (entry(id)?.variants[mv.rawValue].flatMap { $0.totalBytes ?? $0.estimatedBytes } ?? 0)
        }
    }

    /// Bytes the store needs for the row at `v`: the transfer plus what a conversion produces.
    private func missingBytes(_ row: ModelRow, _ v: Variant) -> Int64 {
        row.modelIds.reduce(transferBytes(row, v)) { sum, id in
            let minRel = requirements.models.first { $0.modelId == id }?.minRelease ?? 1
            let mv = memberVariant(id, v)
            guard let c = converters[id], !isInstalledAnywhere(id, mv, minRelease: minRel) else { return sum }
            return sum + c.producedBytes(for: mv)
        }
    }

    private func missingDependencyBytes(_ c: any LocalConverter, _ v: Variant) -> Int64 {
        c.dependencies(for: v).reduce(0) { sum, d in
            if isInstalledAnywhere(d.modelId, d.variant, minRelease: d.minRelease) { return sum }
            return sum + (catalogueEntry(d.modelId)?.variants[d.variant.rawValue].flatMap { $0.totalBytes ?? $0.estimatedBytes } ?? 0)
        }
    }

    private func licenseNeedingAcceptance(_ row: ModelRow) -> CatalogueEntry? {
        row.modelIds.compactMap(entry).first { e in
            e.license.acceptance == .clickThrough
                && !installs.installed.contains { $0.modelId == e.modelId && $0.licenseId == e.license.id && $0.licenseAcceptedAt != nil }
        }
    }

    /// Get / Switch for the chosen variant of a row. Checks space, then the license step, then downloads.
    public func get(_ rowId: String) {
        guard let row = row(rowId), installTask == nil, canDownload, row.inCatalogue, !row.variantConflict,
              externalDownloads[rowId] == nil else {
            if let row = self.row(rowId), !row.inCatalogue { activities[rowId] = .issue(.notInCatalogue) }
            return
        }
        let v = selection[rowId] ?? row.variants.first ?? .native
        if case .installed = action(for: row) { return }
        let needed = missingBytes(row, v)
        let free = effectiveFreeBytes
        if needed > free {
            activities[rowId] = .issue(.notEnoughSpace(needed: needed, free: free, volume: effectiveVolumeName))
            return
        }
        activities[rowId] = nil
        if let e = licenseNeedingAcceptance(row) {
            prepareLicense(row: row, entry: e, variant: v)
            return
        }
        startInstall(row, v, accepted: false)
    }

    private func prepareLicense(row: ModelRow, entry e: CatalogueEntry, variant v: Variant) {
        let transport = self.transport
        let converter = converters[e.modelId]
        Task { [weak self] in
            let text = if let converter { converter.licenseText } else { await Self.loadLicenseText(entry: e, variant: v, transport: transport) }
            guard let self else { return }
            var content = Self.acceptanceContent(entry: e, variant: v)
            if let converter { content.licenseURL = converter.licenseURL }
            self.licenseRequest = LicenseRequest(rowId: row.id, modelId: e.modelId, content: content, text: text,
                                                 needsHFSignIn: self.hfGate(e), hfSignedIn: self.hfSignedIn)
        }
    }

    nonisolated static func acceptanceContent(entry e: CatalogueEntry, variant v: Variant) -> LicenseSheetContent {
        var c = LicenseSheetContent(entry: e, variant: v)
        c.reviewOnly = false
        if e.origin == .localConversion {
            c.title = "Convert \(e.displayName) on this Mac"
            c.checkboxText = "I have read the \(c.licenseName) and confirm I may use this model where I am."
            c.acceptTitle = "Accept & Convert"
            return c
        }
        c.title = "Get \(e.displayName)"
        c.checkboxText = "I have read the \(c.licenseName) and will use this model only as it allows."
        c.acceptTitle = "Accept & Get"
        return c
    }

    /// The license file of the model's manifest (spec §2.2 `files`), nil when it cannot be read.
    nonisolated static func loadLicenseText(entry e: CatalogueEntry, variant v: Variant, transport: any BlobTransport) async -> String? {
        guard let ref = e.variants[v.rawValue]?.manifest ?? e.variants.values.compactMap(\.manifest).first,
              let mURL = try? HuggingFaceURL.resolve(manifest: ref),
              let mBytes = try? await fetchBounded(mURL, limit: ref.bytes, transport: transport),
              CanonicalJSON.sha256Hex(mBytes) == ref.sha256,
              let manifest = try? ModelManifest.decode(from: mBytes),
              let file = manifest.license.file, let aux = manifest.files[file], let remote = aux.remote, let src = manifest.source,
              let url = try? HuggingFaceURL.resolve(repo: src.repo, revision: src.revision, path: remote),
              let data = try? await fetchBounded(url, limit: min(aux.bytes, LicenseText.maxBytes), transport: transport),
              CanonicalJSON.sha256Hex(data) == aux.sha256 || Int64(data.count) < aux.bytes
        else { return nil }
        return LicenseText.readable(data)
    }

    private nonisolated static func fetchBounded(_ url: URL, limit: Int64, transport: any BlobTransport) async throws -> Data {
        let r = try await transport.fetch(url, from: 0)
        var d = Data()
        for try await chunk in r.body {
            d.append(chunk)
            if Int64(d.count) >= limit { break }
        }
        return d
    }

    /// "Accept & Get": records the acceptance with the install (once per license id) and downloads.
    public func acceptLicense() {
        guard let req = licenseRequest, let row = row(req.rowId) else { return }
        licenseRequest = nil
        startInstall(row, selection[row.id] ?? row.variants.first ?? .native, accepted: true)
    }

    /// "Back": nothing was written.
    public func declineLicense() { licenseRequest = nil }

    private func startInstall(_ row: ModelRow, _ v: Variant, accepted: Bool) {
        let total = transferBytes(row, v)
        activities[row.id] = .downloading(DownloadProgress(variant: v, doneBytes: 0, totalBytes: total, bytesPerSecond: 0))
        let switching = row.installedVariant.flatMap { $0 != v ? $0 : nil }
        runningInstall = PausedDownload(rowId: row.id, modelId: row.modelIds[0], variant: v)
        installTask = Task { [weak self] in
            guard let self else { return }
            await self.runInstall(row, v, accepted: accepted, replacing: switching, total: total)
        }
    }

    private final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private var finished: Int64 = 0
        let started = Date()
        func finish(_ bytes: Int64) { lock.withLock { finished += bytes } }
        var base: Int64 { lock.withLock { finished } }
    }

    private func runInstall(_ row: ModelRow, _ v: Variant, accepted: Bool, replacing old: Variant?, total: Int64) async {
        let store = store, transport = transport
        let key = requirementKey
        let tracker = Progress()
        do {
            for id in row.modelIds {
                try Task.checkCancellation()
                let mv = memberVariant(id, v)
                if let c = converters[id] {
                    try await runConversion(c, row: row, variant: v, member: mv, accepted: accepted, total: total, tracker: tracker)
                    continue
                }
                guard let e = entry(id), e.variants[mv.rawValue] != nil else { throw StoreError.noManifest(mv) }
                let minRel = requirements.models.first { $0.modelId == id }?.minRelease ?? 1
                let base = tracker.base
                _ = try await store.install(entry: e, variant: mv, app: key, minRelease: minRel, transport: transport,
                                            acceptLicense: { _ in accepted }) { [weak self] p in
                    let done = min(total, base + p.bytesDone)
                    let dt = Date().timeIntervalSince(tracker.started)
                    Task { @MainActor in self?.report(row.id, v, done: done, total: total, rate: dt > 0.2 ? Double(done) / dt : 0) }
                }
                tracker.finish(e.variants[mv.rawValue].flatMap { $0.totalBytes ?? $0.estimatedBytes } ?? 0)
            }
            if let old {
                await willRelease?(row.modelIds)
                for id in row.modelIds {
                    let oldV = memberVariant(id, old), newV = memberVariant(id, v)
                    if oldV != newV { try await store.removeRequirement(app: key, modelId: id, variant: oldV) }
                }
                _ = try await store.collectGarbage()
            }
            activities[row.id] = nil
        } catch is CancellationError {
            activities[row.id] = nil
        } catch StoreError.licenseDeclined {
            activities[row.id] = nil
        } catch StoreError.downloadInProgress(let by) {
            // Raced another process to the same download (its record was not in our last reload): show it, do not fail.
            activities[row.id] = nil
            await reload()
            if externalDownloads[row.id] == nil {
                activities[row.id] = .issue(.failed("\(ExternalDownload.name(forBundleId: by)) is already downloading it."))
            }
        } catch StoreError.notEnoughSpace(let needed?, let free?, let volume) {
            activities[row.id] = .issue(.notEnoughSpace(needed: needed, free: free, volume: volume ?? effectiveVolumeName))
        } catch {
            let gated = row.modelIds.compactMap { entry($0) }.first { $0.license.acceptance != .none }
            switch Self.installFailure(error, gated: gated != nil, appName: app.name) {
            case .signIn:
                activities[row.id] = nil
                if let e = gated ?? entry(row.modelIds[0]) {
                    let content = Self.acceptanceContent(entry: e, variant: v)
                    licenseRequest = LicenseRequest(rowId: row.id, modelId: e.modelId, content: content, text: nil,
                                                    needsHFSignIn: true, hfSignedIn: hfSignedIn)
                }
            case .message(let text):
                activities[row.id] = .issue(.failed(text))
            }
        }
        // Reload BEFORE the flag drops: a caller polling `isInstalling` (QU's `ModelSource.install`) reads the rows the
        // moment it turns false and must find the finished install there, not the pre-install `installs`.
        await reload()
        installTask = nil
        runningInstall = nil
    }

    /// A conversion row's member: its `from` dependencies through the catalogue path, then the app's converter.
    private func runConversion(_ c: any LocalConverter, row: ModelRow, variant v: Variant, member mv: Variant, accepted: Bool,
                               total: Int64, tracker: Progress) async throws {
        let store = store, transport = transport, key = requirementKey, id = c.modelId
        let minRel = requirements.models.first { $0.modelId == id }?.minRelease ?? 1
        if isInstalledForApp(id, mv, minRelease: minRel) { return }
        for d in c.dependencies(for: mv) {
            try Task.checkCancellation()
            if isInstalledForApp(d.modelId, d.variant, minRelease: d.minRelease) { continue }
            guard let e = catalogueEntry(d.modelId), e.variants[d.variant.rawValue] != nil else {
                throw LocalConversionError.dependencyNotInCatalogue(d.modelId)
            }
            let fetched = !isInstalledAnywhere(d.modelId, d.variant, minRelease: d.minRelease)
            let base = tracker.base
            do {
                _ = try await store.install(entry: e, variant: d.variant, app: key, minRelease: d.minRelease, transport: transport,
                                            acceptLicense: { _ in false }) { [weak self] p in
                    let done = min(total, base + p.bytesDone)
                    let dt = Date().timeIntervalSince(tracker.started)
                    Task { @MainActor in self?.report(row.id, v, done: done, total: total, rate: dt > 0.2 ? Double(done) / dt : 0) }
                }
            } catch StoreError.licenseDeclined {
                throw LocalConversionError.dependencyLicenseNotAccepted(e.displayName)
            }
            if fetched { tracker.finish(e.variants[d.variant.rawValue].flatMap { $0.totalBytes ?? $0.estimatedBytes } ?? 0) }
        }
        try Task.checkCancellation()
        // Same record as a download: the earlier acceptance of this license id, else the one just given.
        var acceptedAt: String?
        if c.license.acceptance == .clickThrough {
            let current = try await store.installs()
            acceptedAt = current.installed.first { $0.modelId == id && $0.licenseId == c.license.id && $0.licenseAcceptedAt != nil }?.licenseAcceptedAt
            if acceptedAt == nil, accepted { acceptedAt = ISO8601DateFormatter().string(from: Date()) }
        }
        let context = LocalConversionContext(variant: mv, store: store, app: key, minRelease: minRel, licenseAcceptedAt: acceptedAt)
        let base = tracker.base
        defer { context.cleanUp() }
        try await c.install(variant: mv, progress: { [weak self] p in
            Task { @MainActor in self?.reportConversion(row.id, v, p, base: base, total: total, started: tracker.started) }
        }, context: context)
        let after = try await store.installs()
        guard after.installed.contains(where: { $0.modelId == id && $0.variant == mv && $0.release >= minRel }),
              after.requirements.contains(where: { $0.app == key && $0.modelId == id && $0.variant == mv })
        else { throw LocalConversionError.notRegistered(c.displayName) }
        tracker.finish(c.downloadBytes(for: mv))
    }

    private func reportConversion(_ rowId: String, _ v: Variant, _ r: ConversionProgress, base: Int64, total: Int64, started: Date) {
        guard case .downloading(var p)? = activities[rowId] else { return }
        switch r.phase {
        case .downloading:
            if p.phase == .converting { return }
            p.doneBytes = max(p.doneBytes, min(total, base + r.doneBytes))
            let dt = Date().timeIntervalSince(started)
            p.bytesPerSecond = dt > 0.2 ? Double(p.doneBytes) / dt : 0
            p.verifying = false
        case .converting:
            p.phase = .converting; p.verifying = false; p.bytesPerSecond = 0
            p.doneBytes = max(0, min(r.doneBytes, r.totalBytes)); p.totalBytes = r.totalBytes
        }
        activities[rowId] = .downloading(p)
    }

    private func report(_ rowId: String, _ v: Variant, done: Int64, total: Int64, rate: Double) {
        guard case .downloading(var p)? = activities[rowId], p.phase == .downloading else { return }
        p.doneBytes = max(p.doneBytes, done); p.bytesPerSecond = rate; p.verifying = p.doneBytes >= total && total > 0
        activities[rowId] = .downloading(p)
    }

    /// Stops the transfer. The store keeps the partial blob; Get resumes there.
    public func cancel() { installTask?.cancel() }

    // MARK: - Quit

    /// True while this app is downloading or converting a model.
    public var hasRunningInstall: Bool { installTask != nil }

    /// The answer for `applicationShouldTerminate`. With nothing running: `.terminateNow`. While a model downloads, asks
    /// ("A model is downloading: quitting pauses it; it resumes next time" · Quit / Keep downloading): Quit records what
    /// was running as paused (the next launch offers Resume; the partial files stay), stops the transfer and returns
    /// `.terminateNow`; Keep downloading returns `.terminateCancel`. `ask` is the alert (a test passes its answer).
    public func terminateReply(ask: (@MainActor (_ message: String, _ detail: String) -> Bool)? = nil) -> NSApplication.TerminateReply {
        guard installTask != nil else { return .terminateNow }
        let converting: Bool
        if let id = runningInstall?.rowId, case .downloading(let p)? = activities[id] { converting = p.phase == .converting } else { converting = false }
        let message = converting ? "A model is being converted" : "A model is downloading"
        let detail = converting
            ? "Quitting stops the conversion. Get starts it again next time."
            : "Quitting pauses it; it resumes next time (the part already downloaded is kept)."
        let quit = (ask ?? Self.alert)(message, detail)
        guard quit else { return .terminateCancel }
        if let r = runningInstall { store.savePausedDownloads([r]) }
        installTask?.cancel()
        return .terminateNow
    }

    private static let alert: @MainActor (String, String) -> Bool = { message, detail in
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = message
        a.informativeText = detail
        a.addButton(withTitle: "Quit")
        a.addButton(withTitle: "Keep downloading")
        return a.runModal() == .alertFirstButtonReturn
    }

    /// Waits for the running install (tests, shutdown).
    public func waitForInstall() async { await installTask?.value }

    public func dismissIssue(_ rowId: String) { activities[rowId] = nil }

    // MARK: - Hugging Face sign-in

    /// Saves the token (Keychain when this controller has a token store) and uses it for the next downloads.
    public func saveHFToken(_ token: String) {
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hfTokens { try? hfTokens.save(t) }
        hfCache.token = t.isEmpty ? nil : t
        hfSignedIn = hfCache.token != nil
        if var r = licenseRequest { r.hfSignedIn = hfSignedIn; licenseRequest = r }
    }

    /// The transport for the app: `URLSession`, with the cached Hugging Face token sent to huggingface.co only.
    public static func liveTransport(cache: HFTokenCache) -> URLSessionTransport {
        URLSessionTransport(bearerToken: { cache.token })
    }

    // MARK: - Remove

    /// Builds the confirmation for removing this app's requirement of the row's installed variant.
    public func requestRemoval(_ rowId: String) {
        guard let row = row(rowId), row.canRemove, let v = row.installedVariant else { return }
        if let p = preview?.removal, p.rowId == rowId { removalPrompt = p; return }
        let holders = installs.requirements.filter { r in
            row.modelIds.contains(r.modelId) && r.variant == memberVariant(r.modelId, v) && !isOwnKey(r.app)
        }
        var users: [SuiteApp] = []
        for h in holders {
            let a = SuiteApp.lookup(h.app) ?? SuiteApp(id: h.app, name: h.app)
            if !users.contains(a) { users.append(a) }
        }
        let keys = Set(row.modelIds.map { ModelKey(modelId: $0, variant: memberVariant($0, v)) })
        var freed: Int64 = 0, kept: Int64 = 0
        if holders.isEmpty {
            freed = StorageMath.bytesFreed(removing: keys, installed: blobs)
            var all: [String: Int64] = [:]
            for b in blobs where keys.contains(b.key) { all.merge(b.blobs) { a, _ in a } }
            kept = all.values.reduce(0, +) - freed
        }
        removalPrompt = RemovalPrompt(rowId: rowId, title: row.title, variant: v, stillUsedBy: users, bytesFreed: freed,
                                      keptSharedBytes: kept, queuedJobs: jobsUsing(row.modelIds),
                                      downloadBytes: row.downloadSizes[v] ?? row.sizes[v] ?? 0)
    }

    public func cancelRemoval() { removalPrompt = nil }

    /// Removes this app's requirement, then collects garbage: blobs nothing else (another app, a live lease) needs are deleted.
    @discardableResult
    public func confirmRemoval() async throws -> RemovalResult? {
        guard let prompt = removalPrompt, let row = row(prompt.rowId) else { return nil }
        removalPrompt = nil
        if preview != nil { return nil }
        let stillUsed = prompt.stillUsedBy
        await willRelease?(row.modelIds)
        for id in row.modelIds { try await store.removeRequirement(app: requirementKey, modelId: id, variant: memberVariant(id, prompt.variant)) }
        let report = try await store.collectGarbage()
        await reload()
        return RemovalResult(freedBytes: report.removedBlobBytes, stillUsedBy: stillUsed)
    }

    // MARK: - Acquire

    /// Resolves the models at `variant` under store leases, all or nothing. The caller keeps the lease for the whole job step
    /// and calls `release()` when the step ends, is cancelled or fails.
    public func acquire(modelIds: [String], variant: Variant) async throws -> ModelLease {
        let lease = ModelLease(store: store)
        do {
            for id in modelIds {
                let mv = memberVariant(id, variant)
                do {
                    lease.add(ModelKey(modelId: id, variant: mv),
                              try await store.resolve(modelId: id, variant: mv, app: requirementKey))
                } catch let e as StoreError {
                    switch e {
                    case .notRequired, .notInstalled:
                        throw ModelAcquireError.notInstalled(entry(id)?.displayName ?? id)
                    default: throw e
                    }
                }
            }
        } catch {
            await lease.release()
            throw error
        }
        return lease
    }

    // MARK: - Messages

    /// Where a failure happened: a catalogue refresh, or the install (manifest and blob downloads).
    enum FailureContext { case catalogue, download }

    /// What a failed install does next: open the Hugging Face sign-in sheet, or show this sentence on the row.
    enum InstallFailure: Equatable { case signIn, message(String) }

    /// Only a 401, or a 403 on a model whose catalogue entry asks for acceptance (`gated`: not `acceptance: none`), is a
    /// sign-in problem. Every other status has its own sentence.
    nonisolated static func installFailure(_ error: Error, gated: Bool, appName: String) -> InstallFailure {
        if case StoreError.http(let code) = error {
            if code == 401 || (code == 403 && gated) { return .signIn }
            if code == 403 { return .message("Hugging Face refused the download. Try again later. If it keeps failing, check your connection or VPN.") }
        }
        return .message(describe(error, appName: appName, context: .download))
    }

    nonisolated static func newerVersionLine(count: Int, appName: String) -> String? {
        count <= 0 ? nil : count == 1 ? "1 model needs a newer version of \(appName)." : "\(count) models need a newer version of \(appName)."
    }

    nonisolated static func updateText(_ reason: UpdateReason, appName: String) -> String {
        switch reason {
        case .schema(let schema) where schema.contains("catalog"):
            return "This version of \(appName) cannot read the model catalogue any more. Update \(appName) in Quantum Portal, then try again."
        case .schema, .minClient:
            return "The model store needs a newer version of \(appName). Update \(appName) in Quantum Portal, then try again."
        case .storeClient:
            return "This model needs a newer version of \(appName). Update \(appName) in Quantum Portal, then try again."
        }
    }

    nonisolated static func describe(_ error: Error, appName: String = "the app", context: FailureContext = .download) -> String {
        switch error {
        case StoreError.downloadInProgress(let by): return "\(ExternalDownload.name(forBundleId: by)) is already downloading it."
        case StoreError.updateRequired(let reason): return updateText(reason, appName: appName)
        case StoreError.http where context == .catalogue:
            return "The model catalogue could not be loaded right now. Try again later."
        default: break
        }
        if (error as NSError).domain == NSURLErrorDomain {
            return context == .catalogue
                ? "No connection to the model catalogue. Check your connection, then press Retry."
                : "The connection dropped. Press Get to resume where it stopped."
        }
        if let e = error as? LocalizedError, let text = e.errorDescription { return text }
        return "Something went wrong. Try again. If it keeps failing, quit and reopen the app."
    }
}
