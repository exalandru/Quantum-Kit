import Foundation
import Testing
import QuantumStore
@testable import QuantumModels

// MARK: - Environment (temp store + in-memory transport; never the network)

final class FreeBox: @unchecked Sendable {
    private let lock = NSLock(); private var v: Int64 = 0
    var value: Int64 { get { lock.withLock { v } } set { lock.withLock { v = newValue } } }
}

let licenseText = "TEST COMMUNITY LICENSE\nYou may use this model if your revenue is below 10M."

@MainActor
struct Env {
    let transport: MemoryTransport
    let cat: MemoryCatalogue
    let store: ModelStore
    let layout: StoreLayout
    let models: AppModels
    /// Free bytes this Env's controller sees (per Env: suites run in parallel).
    let free: FreeBox

    static func requirements() -> AppRequirements {
        AppRequirements(models: [
            AppRequirement(modelId: "hone-a", minRelease: 1, defaultVariant: .native, optional: false, section: "Needed by every job", group: "Hone 1.0", role: "two weights"),
            AppRequirement(modelId: "hone-b", minRelease: 1, defaultVariant: .native, optional: false, section: "Needed by every job", group: "Hone 1.0", role: "two weights"),
            AppRequirement(modelId: "alpha", minRelease: 1, defaultVariant: .q8, optional: true, section: "Alpha", sectionHint: "pick what you use", role: "Balanced"),
            AppRequirement(modelId: "beta", minRelease: 1, defaultVariant: .q8, optional: true),
            AppRequirement(modelId: "gated", minRelease: 1, defaultVariant: .q6, optional: true, section: "Alpha"),
        ])
    }

    static func make(requirements: AppRequirements = requirements(), free: Int64 = 10_000_000_000, app: SuiteApp = .qu,
                     online: Bool = true, converters: [any LocalConverter] = [],
                     extra: (MemoryCatalogue) throws -> Void = { _ in }) async throws -> Env {
        let transport = MemoryTransport()
        let cat = MemoryCatalogue(transport: transport)
        func dit(_ id: String, _ v: Variant) -> MemoryCatalogue.File {
            let variantSeed: Int = v == .q8 ? 1 : v == .q6 ? 2 : 3
            let idSeed: Int = id.utf8.reduce(0) { $0 + Int($1) } % 100
            let seed = UInt8((variantSeed + idSeed * 3) % 250)
            return MemoryCatalogue.File(remote: "\(id)/\(v.rawValue)/dit.bin", logical: "dit.bin", component: "transformer",
                                       data: MemoryCatalogue.pattern(300_000, seed: seed))
        }
        let vae = MemoryCatalogue.File(remote: "shared/vae.bin", logical: "vae.bin", component: "vae", data: MemoryCatalogue.pattern(100_000, seed: 9))
        let apache = License(id: "apache", name: "Apache-2.0", acceptance: .none, contentFilter: .none)
        for id in ["alpha", "beta"] {
            try cat.add(modelId: id, displayName: id == "alpha" ? "Alpha" : "Beta", license: apache,
                        variants: [.q8, .q6, .q4].map { .init(variant: $0, files: [dit(id, $0), vae]) })
        }
        for id in ["hone-a", "hone-b"] {
            try cat.add(modelId: id, displayName: id, license: License(id: "bsd", name: "BSD-3-Clause", acceptance: .none, contentFilter: .none),
                        variants: [.init(variant: .native, files: [.init(remote: "\(id)/w.bin", logical: "w.bin", component: "m", data: MemoryCatalogue.pattern(2_000, seed: id == "hone-a" ? 4 : 5))])])
        }
        let lic = License(id: "gated-lic", name: "Gated Community License", file: "LICENSE", acceptance: .clickThrough,
                          label: "Free below 10 M revenue.", contentFilter: .none)
        let licFile = MemoryCatalogue.File(remote: "gated/LICENSE", logical: "LICENSE", component: nil, data: Data(licenseText.utf8))
        try cat.add(modelId: "gated", displayName: "Gated", license: lic,
                    variants: [.q6, .q4].map { .init(variant: $0, files: [dit("gated", $0), licFile]) })
        try extra(cat)
        try cat.publish()
        let layout = StoreLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent("qm-test-\(UUID().uuidString)", isDirectory: true))
        let store = ModelStore(layout: layout, bundleId: "com.exalandru.test")
        let freeBox = FreeBox()
        let models = AppModels(app: app, requirements: requirements, store: store, transport: transport,
                               recommend: { $0.modelId == "alpha" ? .q6 : nil }, freeSpace: { _ in freeBox.value },
                               localConverters: converters)
        freeBox.value = free
        try await store.open()
        _ = try await CatalogueClient().refresh(store: store, transport: transport)
        if online { await models.start() } else { transport.offline = true; await models.start() }
        return Env(transport: transport, cat: cat, store: store, layout: layout, models: models, free: freeBox)
    }

    func cleanup() { try? FileManager.default.removeItem(at: layout.root) }

    /// Installs a model for another app straight into the store (the Portal / another suite app).
    func installForOtherApp(_ id: String, _ v: Variant, app: String) async throws {
        let e = cat.entries.first { $0.modelId == id }!
        _ = try await store.install(entry: e, variant: v, app: app, minRelease: 1, transport: transport, acceptLicense: { _ in true })
        await models.reload()
    }

    func waitFor(_ cond: @MainActor () -> Bool) async {
        for _ in 0..<200 where !cond() { try? await Task.sleep(for: .milliseconds(25)) }
    }
}

// MARK: - Tests

@MainActor
@Suite(.serialized) struct AppModelsTests {
    @Test func rowsGroupedPerSpec() async throws {
        let env = try await Env.make(); defer { env.cleanup() }
        let m = env.models
        #expect(m.sections.map(\.title) == ["Needed by every job", "Alpha", "Optional models"])
        #expect(m.sections[1].hint == "pick what you use")
        // Two requirements with `group` are ONE row named after the group.
        let hone = try #require(m.row("Hone 1.0"))
        #expect(hone.modelIds == ["hone-a", "hone-b"] && hone.isRequired && hone.isFixed && !hone.canRemove)
        #expect(hone.title == "Hone 1.0" && hone.role == "two weights")
        #expect(hone.sizes[.native] == 4_000)
        #expect(m.rows.map(\.id) == ["Hone 1.0", "alpha", "gated", "beta"])   // grouped by section, order of first appearance
        let alpha = try #require(m.row("alpha"))
        #expect(alpha.variants == [.q8, .q6, .q4] && alpha.recommended == .q6 && m.selection["alpha"] == .q6)
        #expect(alpha.title == "Alpha" && alpha.licenseNames == ["Apache-2.0"])
        #expect(m.row("beta")?.recommended == nil && m.selection["beta"] == .q8)   // app default when nothing is recommended
    }

    @Test func installShowsStateAndUsage() async throws {
        let env = try await Env.make(); defer { env.cleanup() }
        let m = env.models
        #expect(m.action(for: m.row("alpha")!) == .get)
        m.get("alpha")
        #expect(m.isInstalling)
        await m.waitForInstall()
        let alpha = try #require(m.row("alpha"))
        #expect(alpha.installedVariant == .q6 && m.action(for: alpha) == .installed && m.activities["alpha"] == nil)
        #expect(m.usedBytes == 400_000)               // distinct blobs of what this app requires: DiT + VAE
        // Group row: both models installed under this app's key.
        m.get("Hone 1.0"); await m.waitForInstall()
        #expect(m.row("Hone 1.0")?.installedVariant == .native)
        let installs = try await env.store.installs()
        #expect(installs.requirements.filter { $0.app == "com.exalandru.qu" }.map(\.modelId).sorted() == ["alpha", "hone-a", "hone-b"])
        // Installing a second precision of the same model is a Switch, not a second install.
        m.select("alpha", .q4)
        #expect(m.action(for: m.row("alpha")!) == .switchTo(.q4))
    }

    /// A caller that polls `isInstalling` (QU's `ModelSource.install`) must find the model installed the moment the flag drops:
    /// the flag used to drop before the post-install reload, so the caller saw a finished install as "stopped".
    @Test func installingFlagDropsOnlyAfterTheRowsAreReloaded() async throws {
        let env = try await Env.make(); defer { env.cleanup() }
        let m = env.models
        for id in ["alpha", "Hone 1.0", "beta"] {
            m.get(id)
            #expect(m.isInstalling)
            while m.isInstalling { await Task.yield() }
            #expect(m.row(id)?.installedVariant != nil, "\(id): not installed when isInstalling dropped")
            #expect(m.activities[id] == nil)
        }
    }

    @Test func alsoChipsFromOtherAppsRequirements() async throws {
        let env = try await Env.make(); defer { env.cleanup() }
        try await env.installForOtherApp("alpha", .q8, app: SuiteApp.qis.bundleId)
        try await env.installForOtherApp("beta", .q8, app: "com.exalandru.portal")     // not a suite app: no chip
        #expect(env.models.row("alpha")?.alsoUsedBy == [.qis])
        #expect(env.models.row("beta")?.alsoUsedBy == [])
        #expect(env.models.row("alpha")?.installedVariant == nil)     // another app's install is not installed *for this app*
    }

    @Test func switchDownloadsOnlyDifferingFilesThenDropsOldVariant() async throws {
        let env = try await Env.make(); defer { env.cleanup() }
        let m = env.models
        m.select("alpha", .q8); m.get("alpha"); await m.waitForInstall()
        let vae = MemoryCatalogue.fileURL("shared/vae.bin")
        #expect(env.transport.calls(to: vae).count == 1)
        m.select("alpha", .q4); m.get("alpha"); await m.waitForInstall()
        #expect(env.transport.calls(to: vae).count == 1)                      // the shared VAE was not downloaded again
        #expect(m.row("alpha")?.installedVariant == .q4)
        let installs = try await env.store.installs()
        #expect(installs.requirements.filter { $0.modelId == "alpha" }.map(\.variant) == [.q4])   // old requirement removed
        #expect(installs.installed.filter { $0.modelId == "alpha" }.map(\.variant) == [.q4])      // and garbage collected
    }

    @Test func cancelKeepsPartAndGetResumes() async throws {
        let env = try await Env.make(); defer { env.cleanup() }
        let m = env.models
        let dit = MemoryCatalogue.fileURL("alpha/q6/dit.bin")
        env.transport.pauseOnce(dit, afterBytes: 100_000)
        m.get("alpha")
        await env.waitFor { if case .downloading(let p)? = m.activities["alpha"] { return p.doneBytes >= 100_000 } else { return false } }
        guard case .downloading(let p)? = m.activities["alpha"] else { Issue.record("no progress"); return }
        #expect(p.variant == .q6 && p.totalBytes == 400_000 && p.fraction > 0)
        m.cancel(); await m.waitForInstall()
        #expect(m.activities["alpha"] == nil && m.row("alpha")?.installedVariant == nil)
        let parts = (try? FileManager.default.contentsOfDirectory(atPath: env.layout.tmpDir.path))?.filter { $0.hasSuffix(".part") } ?? []
        #expect(!parts.isEmpty)                                                // Cancel keeps what was downloaded
        env.transport.resetCalls()
        m.get("alpha"); await m.waitForInstall()
        #expect(m.row("alpha")?.installedVariant == .q6)
        #expect(env.transport.calls(to: dit).first?.offset ?? 0 > 0)           // Get resumed where it stopped
    }

    @Test func removeSharedThenLastUser() async throws {
        let env = try await Env.make(); defer { env.cleanup() }
        let m = env.models
        m.select("alpha", .q8); m.get("alpha"); await m.waitForInstall()
        try await env.installForOtherApp("alpha", .q8, app: SuiteApp.qis.bundleId)
        // Another app still uses it: nothing is freed, files stay.
        m.requestRemoval("alpha")
        var prompt = try #require(m.removalPrompt)
        #expect(prompt.stillUsedBy == [.qis] && prompt.bytesFreed == 0 && prompt.downloadBytes == 400_000)
        let shared = try #require(try await m.confirmRemoval())
        #expect(shared.freedBytes == 0 && shared.stillUsedBy == [.qis])
        #expect(m.row("alpha")?.installedVariant == nil)
        #expect(FileManager.default.fileExists(atPath: env.layout.manifestURL(modelId: "alpha", variant: .q8, release: 1).path))
        // The last user removes it: the bytes are freed, and the dialog announced the same number.
        try await env.store.removeRequirement(app: SuiteApp.qis.bundleId, modelId: "alpha", variant: .q8)
        m.select("alpha", .q8); m.get("alpha"); await m.waitForInstall()
        m.requestRemoval("alpha")
        prompt = try #require(m.removalPrompt)
        #expect(prompt.stillUsedBy.isEmpty && prompt.bytesFreed == 400_000 && prompt.keptSharedBytes == 0)
        let last = try #require(try await m.confirmRemoval())
        #expect(last.freedBytes == prompt.bytesFreed)
        #expect(!FileManager.default.fileExists(atPath: env.layout.manifestURL(modelId: "alpha", variant: .q8, release: 1).path))
    }

    @Test func removeKeepsFilesAnotherInstalledModelNeeds() async throws {
        let env = try await Env.make(); defer { env.cleanup() }
        let m = env.models
        m.select("alpha", .q8); m.get("alpha"); await m.waitForInstall()
        m.select("beta", .q8); m.get("beta"); await m.waitForInstall()       // beta shares the VAE blob with alpha
        m.requestRemoval("alpha")
        let p = try #require(m.removalPrompt)
        #expect(p.bytesFreed == 300_000 && p.keptSharedBytes == 100_000)    // the VAE stays: beta needs it
        _ = try await m.confirmRemoval()
        #expect(m.row("beta")?.installedVariant == .q8)
    }

    @Test func willReleaseFiresBeforeRemovalAndBeforeSwitchDrop() async throws {
        let env = try await Env.make(); defer { env.cleanup() }
        let m = env.models
        // Each call records what the store still held at that moment: the hook must run before anything is removed.
        var calls: [(ids: [String], reqs: Int, installed: Int)] = []
        m.willRelease = { ids in
            let i = (try? await env.store.installs()) ?? Installs(requirements: [], installed: [])
            calls.append((ids, i.requirements.filter { $0.modelId == "alpha" }.count, i.installed.filter { $0.modelId == "alpha" }.count))
        }
        // Switch q8 -> q4: the install of q4 adds a requirement, then the hook runs before q8 is dropped.
        m.select("alpha", .q8); m.get("alpha"); await m.waitForInstall()
        #expect(calls.isEmpty)                                                  // a plain install releases nothing
        m.select("alpha", .q4); m.get("alpha"); await m.waitForInstall()
        #expect(calls.count == 1 && calls[0].ids == ["alpha"] && calls[0].reqs == 2 && calls[0].installed == 2)
        #expect(try await env.store.installs().installed.filter { $0.modelId == "alpha" }.map(\.variant) == [.q4])
        // Remove: the hook runs before the requirement is removed and garbage collected.
        m.requestRemoval("alpha")
        #expect(calls.count == 1)                                               // the prompt alone does not release
        _ = try await m.confirmRemoval()
        #expect(calls.count == 2 && calls[1].ids == ["alpha"] && calls[1].reqs == 1 && calls[1].installed == 1)
        #expect(m.row("alpha")?.installedVariant == nil)
    }

    @Test func requiredRowsCannotBeRemoved() async throws {
        let env = try await Env.make(); defer { env.cleanup() }
        env.models.get("Hone 1.0"); await env.models.waitForInstall()
        env.models.requestRemoval("Hone 1.0")
        #expect(env.models.removalPrompt == nil)
    }

    @Test func licenseAcceptedOncePerLicenseId() async throws {
        let env = try await Env.make(); defer { env.cleanup() }
        let m = env.models
        m.get("gated")
        await env.waitFor { m.licenseRequest != nil }
        let req = try #require(m.licenseRequest)
        #expect(req.text == licenseText && req.content.licenseName == "Gated Community License" && req.content.label == "Free below 10 M revenue.")
        #expect(!m.isInstalling)                                              // nothing is downloaded before the user accepts
        let before = try await env.store.installs().installed
        #expect(before.isEmpty)
        // Back: nothing written.
        m.declineLicense()
        let afterBack = try await env.store.installs().installed
        #expect(m.licenseRequest == nil && afterBack.isEmpty)
        // Accept & Get: recorded with the install.
        m.get("gated"); await env.waitFor { m.licenseRequest != nil }
        m.acceptLicense(); await m.waitForInstall()
        let installs = try await env.store.installs()
        let rec = try #require(installs.installed.first)
        #expect(rec.licenseId == "gated-lic" && rec.licenseAcceptedAt != nil)
        // Another precision of the same license id does not ask again.
        m.select("gated", .q4); m.get("gated")
        #expect(m.licenseRequest == nil && m.isInstalling)
        await m.waitForInstall()
        #expect(m.row("gated")?.installedVariant == .q4)
        let after = try await env.store.installs().installed   // the switch dropped q6; the q4 entry reuses the recorded acceptance
        #expect(after.map(\.variant) == [.q4] && after[0].licenseAcceptedAt == rec.licenseAcceptedAt && after[0].licenseId == "gated-lic")
    }

    @Test func offlineCatalogueKeepsCachedRowsAndDisablesGet() async throws {
        let env = try await Env.make(online: false); defer { env.cleanup() }
        let m = env.models
        #expect(m.reachability == .offline && !m.canDownload)
        #expect(m.row("alpha")?.sizes[.q6] == 400_000)                        // the cached catalogue still lists sizes
        m.get("alpha")
        #expect(!m.isInstalling && m.activities["alpha"] == nil)
        env.transport.offline = false
        await m.refreshCatalogue()                                            // Retry
        #expect(m.reachability == .online && m.canDownload)
    }

    @Test func notEnoughSpaceStopsBeforeDownloading() async throws {
        let env = try await Env.make(); defer { env.cleanup() }
        env.free.value = 300_000
        await env.models.reload()
        env.models.get("alpha")
        guard case .issue(.notEnoughSpace(let needed, let free, _))? = env.models.activities["alpha"] else {
            Issue.record("expected a space issue"); return
        }
        #expect(needed == 400_000 && free == 300_000 && !env.models.isInstalling)
        #expect(env.transport.calls(to: MemoryCatalogue.fileURL("alpha/q6/dit.bin")).isEmpty)
    }

    @Test func acquireResolvesUnderLeasesAndReleases() async throws {
        let env = try await Env.make(); defer { env.cleanup() }
        let m = env.models
        m.get("Hone 1.0"); await m.waitForInstall()
        let lease = try await m.acquire(modelIds: ["hone-a", "hone-b"], variant: .native)
        #expect(lease.heldCount == 2)
        let url = try lease.url("hone-a", .native, "w.bin")
        #expect(FileManager.default.fileExists(atPath: url.path))
        let held = try await foreignLeaseDigests(env)
        #expect(!held.isEmpty)
        await lease.release(); await lease.release()                          // safe twice
        #expect(lease.heldCount == 0)
        let after = try await foreignLeaseDigests(env)
        #expect(after.isEmpty)
        // Not installed → typed error, nothing left leased.
        await #expect(throws: ModelAcquireError.notInstalled("Alpha")) { _ = try await m.acquire(modelIds: ["alpha"], variant: .q6) }
    }

    func foreignLeaseDigests(_ env: Env) async throws -> [String] {
        let url = env.layout.leasesDir
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        var out: [String] = []
        for n in names { if let d = try? Data(contentsOf: url.appendingPathComponent(n)), let l = try? Lease.decode(from: d) { out += l.manifests } }
        return out
    }

    @Test func focusSelectsRecommendedAndNamesRow() async throws {
        let env = try await Env.make(); defer { env.cleanup() }
        env.models.select("alpha", .q8)
        env.models.focus = nil
        let m2 = env.models
        m2.applyFocus(ModelsFocus(target: "beta", reason: "The Detail preset uses Beta. Get it."))
        #expect(m2.focusedRowId == "beta")
        m2.applyFocus(ModelsFocus(target: "alpha", reason: "x"))
        #expect(m2.selection["alpha"] == .q8)       // the user's own choice wins over the recommendation
    }
}

@Suite struct SuiteAppTests {
    @Test func websiteIsTheAppsPageOnExalandruCom() {
        #expect(SuiteApp.qu.website.absoluteString == "https://www.exalandru.com/quantum-upscaler")
        #expect(SuiteApp.all.allSatisfy { $0.website.absoluteString.hasPrefix("https://www.exalandru.com/quantum-") })
    }

    @Test func lookupAcceptsIdAndBundleId() {
        #expect(SuiteApp.lookup("qu") == .qu && SuiteApp.lookup("qvu") == nil && SuiteApp.lookup("com.exalandru.qmc") == .qmc && SuiteApp.lookup("com.exalandru.qfm") == nil && SuiteApp.lookup("com.exalandru.portal") == nil)
        #expect(SuiteApp.all.map(\.id) == ["qis", "qu", "qmc", "qme"])
    }
    @Test func everySuiteAppHasAnIcon() {
        for a in SuiteApp.all { #expect(a.icon != nil, "missing icon for \(a.id)") }
    }
}
