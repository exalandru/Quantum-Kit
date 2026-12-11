import AppKit
import Foundation
import Testing
import QuantumStore
@testable import QuantumModels

/// Shared-store sync in the Models controller (spec §4.4): reload on another process's change, "Downloading in <App>…",
/// no duplicate download, quit warning and resume.
@MainActor
@Suite(.serialized) struct StoreSyncModelsTests {
    private func otherApp(_ env: Env, _ bundle: String) -> ModelStore {
        ModelStore(layout: env.layout, bundleId: bundle)
    }

    @Test func installByAnotherAppAppearsWithoutManualReload() async throws {
        let env = try await Env.make(); defer { env.cleanup() }
        env.models.changeDebounce = 0.1
        env.models.observeStore()
        #expect(env.models.row("beta")?.installedVariant == nil)
        // The Portal installs for QU straight into the store; QU's controller is not told.
        let portal = otherApp(env, "com.exalandru.portal")
        let e = env.cat.entries.first { $0.modelId == "beta" }!
        _ = try await portal.install(entry: e, variant: .q8, app: SuiteApp.qu.bundleId, minRelease: 1, transport: env.transport, acceptLicense: { _ in true })
        await env.waitFor { env.models.row("beta")?.installedVariant == .q8 }
        #expect(env.models.row("beta")?.installedVariant == .q8)
        // And its removal.
        try await portal.removeRequirement(app: SuiteApp.qu.bundleId, modelId: "beta", variant: .q8)
        await env.waitFor { env.models.row("beta")?.installedVariant == nil }
        #expect(env.models.row("beta")?.installedVariant == nil)
    }

    @Test func downloadInAnotherAppShowsAndBlocksGet() async throws {
        let env = try await Env.make(); defer { env.cleanup() }
        let m = env.models
        m.changeDebounce = 0.1
        m.observeStore()
        let portal = otherApp(env, "com.exalandru.portal")
        let e = env.cat.entries.first { $0.modelId == "alpha" }!
        let dit = MemoryCatalogue.fileURL("alpha/q6/dit.bin")
        env.transport.pauseOnce(dit, afterBytes: 100_000)
        let task = Task { try await portal.install(entry: e, variant: .q6, app: "com.exalandru.portal", minRelease: 1, transport: env.transport, acceptLicense: { _ in true }) }
        await env.waitFor { m.externalDownloads["alpha"] != nil }
        let x = try #require(m.externalDownloads["alpha"])
        #expect(x.appName == "Portal" && x.variant == .q6 && x.totalBytes == 400_000)
        #expect(m.row("alpha")?.installedVariant == nil)
        // Get must not start a second download of the same blobs.
        env.transport.resetCalls()
        m.get("alpha")
        #expect(!m.isInstalling)
        try await Task.sleep(for: .milliseconds(100))
        #expect(env.transport.calls(to: dit).isEmpty)
        task.cancel(); _ = await task.result
        await env.waitFor { m.externalDownloads["alpha"] == nil }
        #expect(m.externalDownloads["alpha"] == nil)
        m.get("alpha"); await m.waitForInstall()                  // free again: resumes the part
        #expect(m.row("alpha")?.installedVariant == .q6)
    }

    @Test func raceForTheSameDownloadSurfacesAsExternalNotAsFailure() async throws {
        let env = try await Env.make(); defer { env.cleanup() }
        let m = env.models
        let portal = otherApp(env, "com.exalandru.portal")
        let tracker = try await portal.claimDownload(modelId: "alpha", variant: .q6, bytesTotal: 400_000)   // after m's last reload
        m.get("alpha"); await m.waitForInstall()
        if case .issue? = m.activities["alpha"] { Issue.record("a download held by another app must not read as a failure") }
        #expect(m.externalDownloads["alpha"]?.appName == "Portal")
        tracker.finish()
    }

    @Test func quitWithoutDownloadJustQuits() async throws {
        let env = try await Env.make(); defer { env.cleanup() }
        var asked = false
        let r = env.models.terminateReply { _, _ in asked = true; return true }
        #expect(r == .terminateNow && !asked)
    }

    @Test func keepDownloadingCancelsTheQuit() async throws {
        let env = try await Env.make(); defer { env.cleanup() }
        let m = env.models
        let dit = MemoryCatalogue.fileURL("alpha/q6/dit.bin")
        env.transport.pauseOnce(dit, afterBytes: 100_000)
        m.get("alpha")
        await env.waitFor { if case .downloading(let p)? = m.activities["alpha"] { return p.doneBytes >= 100_000 } else { return false } }
        var message = ""
        let r = m.terminateReply { msg, _ in message = msg; return false }
        #expect(r == .terminateCancel && message == "A model is downloading")
        #expect(m.isInstalling)                                   // still downloading
        #expect(env.store.takePausedDownloads().isEmpty)          // nothing recorded
        m.cancel(); await m.waitForInstall()
    }

    @Test func quitPausesAndNextLaunchOffersResume() async throws {
        let env = try await Env.make(); defer { env.cleanup() }
        let m = env.models
        let dit = MemoryCatalogue.fileURL("alpha/q6/dit.bin")
        env.transport.pauseOnce(dit, afterBytes: 100_000)
        m.get("alpha")
        await env.waitFor { if case .downloading(let p)? = m.activities["alpha"] { return p.doneBytes >= 100_000 } else { return false } }
        let r = m.terminateReply { _, detail in #expect(detail.contains("resumes next time")); return true }
        #expect(r == .terminateNow)
        await m.waitForInstall()
        let parts = (try? FileManager.default.contentsOfDirectory(atPath: env.layout.tmpDir.path))?.filter { $0.hasSuffix(".part") } ?? []
        #expect(!parts.isEmpty)                                   // the part is kept
        #expect(env.store.activeDownloads(excludingOwn: false).isEmpty)

        // "Next launch": a fresh controller on the same store.
        let again = AppModels(app: .qu, requirements: Env.requirements(), store: ModelStore(layout: env.layout, bundleId: "com.exalandru.test"),
                              transport: env.transport, freeSpace: { _ in 10_000_000_000 })
        await again.start()
        #expect(again.activities["alpha"] == .paused(.q6) && again.selection["alpha"] == .q6)
        env.transport.resetCalls()
        again.get("alpha"); await again.waitForInstall()           // Resume = Get: continues the part
        #expect(again.row("alpha")?.installedVariant == .q6)
        #expect(env.transport.calls(to: dit).first?.offset ?? 0 > 0)
        // The offer is consumed.
        let third = AppModels(app: .qu, requirements: Env.requirements(), store: ModelStore(layout: env.layout, bundleId: "com.exalandru.test"),
                              transport: env.transport, freeSpace: { _ in 10_000_000_000 })
        await third.start()
        #expect(third.activities["alpha"] == nil)
    }
}
