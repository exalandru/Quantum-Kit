import Foundation
import Testing
import QuantumStore
@testable import QuantumModels

/// K1 gap 2: a group row's members install at their own variant (Heart-like fixture: one q8/q6/q4 member + one native member).
// An extension of AppModelsTests so these run serialized with it (they share the fixtures).
extension AppModelsTests {
    static let heartApache = License(id: "apache", name: "Apache-2.0", acceptance: .none, contentFilter: .none)

    static func heartRequirements() -> AppRequirements {
        AppRequirements(models: [
            AppRequirement(modelId: "heart-3b", minRelease: 1, defaultVariant: .q8, optional: true, section: "Music", group: "Heart"),
            AppRequirement(modelId: "heart-tok", minRelease: 1, defaultVariant: .native, optional: true, section: "Music", group: "Heart"),
            AppRequirement(modelId: "dj-a", minRelease: 1, defaultVariant: .q8, optional: true, section: "Other", group: "Disjoint"),
            AppRequirement(modelId: "dj-b", minRelease: 1, defaultVariant: .q4, optional: true, section: "Other", group: "Disjoint"),
        ])
    }

    static func heartExtra(_ cat: MemoryCatalogue) throws {
        func file(_ id: String, _ v: Variant, _ size: Int, _ seed: UInt8) -> MemoryCatalogue.File {
            .init(remote: "\(id)/\(v.rawValue)/w.bin", logical: "w.bin", component: "m", data: MemoryCatalogue.pattern(size, seed: seed))
        }
        try cat.add(modelId: "heart-3b", displayName: "Heart 3B", license: heartApache, variants: [
            .init(variant: .q8, files: [file("heart-3b", .q8, 300_000, 21)]),
            .init(variant: .q6, files: [file("heart-3b", .q6, 200_000, 22)]),
            .init(variant: .q4, files: [file("heart-3b", .q4, 100_000, 23)]),
        ])
        try cat.add(modelId: "heart-tok", displayName: "Heart tokenizer", license: heartApache,
                    variants: [.init(variant: .native, files: [file("heart-tok", .native, 2_000, 24)])])
        try cat.add(modelId: "dj-a", displayName: "A", license: heartApache, variants: [
            .init(variant: .q8, files: [file("dj-a", .q8, 1_000, 31)]), .init(variant: .q6, files: [file("dj-a", .q6, 1_000, 32)])])
        try cat.add(modelId: "dj-b", displayName: "B", license: heartApache, variants: [
            .init(variant: .q4, files: [file("dj-b", .q4, 1_000, 33)]), .init(variant: .native, files: [file("dj-b", .native, 1_000, 34)])])
    }

    func makeHeart() async throws -> Env {
        try await Env.make(requirements: Self.heartRequirements(), extra: Self.heartExtra)
    }

    @Test func rowOffersTheMultiVariantMembersChoicesWithCombinedSizes() async throws {
        let env = try await makeHeart(); defer { env.cleanup() }
        let row = try #require(env.models.row("Heart"))
        #expect(row.variants == [.q8, .q6, .q4] && !row.isFixed && !row.variantConflict && row.inCatalogue)
        #expect(row.sizes[.q8] == 302_000 && row.sizes[.q6] == 202_000 && row.sizes[.q4] == 102_000)
        #expect(env.models.selection["Heart"] == .q8)       // default of the multi-variant member
    }

    @Test func getInstallsEachMemberAtItsOwnVariantAndTheRowIsInstalled() async throws {
        let env = try await makeHeart(); defer { env.cleanup() }
        let m = env.models
        m.select("Heart", .q6)
        m.get("Heart"); await m.waitForInstall()
        #expect(m.activities["Heart"] == nil)
        let installs = try await env.store.installs()
        let mine = installs.requirements.filter { $0.app == "com.exalandru.qu" }.map { "\($0.modelId):\($0.variant.rawValue)" }.sorted()
        #expect(mine == ["heart-3b:q6", "heart-tok:native"])
        let row = try #require(m.row("Heart"))
        #expect(row.installedVariant == .q6 && m.action(for: row) == .installed)
        #expect(m.usedBytes == 202_000)
        // Selecting another variant is a Switch of the multi-variant member only.
        m.select("Heart", .q4)
        #expect(m.action(for: m.row("Heart")!) == .switchTo(.q4))
        m.get("Heart"); await m.waitForInstall()
        let after = try await env.store.installs().requirements.filter { $0.app == "com.exalandru.qu" }
            .map { "\($0.modelId):\($0.variant.rawValue)" }.sorted()
        #expect(after == ["heart-3b:q4", "heart-tok:native"])
        #expect(m.row("Heart")?.installedVariant == .q4)
    }

    @Test func installedStateNeedsEveryMemberAtItsVariant() async throws {
        let env = try await makeHeart(); defer { env.cleanup() }
        try await env.installForOtherApp("heart-3b", .q6, app: SuiteApp.qu.bundleId)
        #expect(env.models.row("Heart")?.installedVariant == nil)      // tokenizer missing
        try await env.installForOtherApp("heart-tok", .native, app: SuiteApp.qu.bundleId)
        #expect(env.models.row("Heart")?.installedVariant == .q6)
    }

    @Test func missingBytesOnlyCountWhatIsNotYetInstalled() async throws {
        let env = try await makeHeart(); defer { env.cleanup() }
        try await env.installForOtherApp("heart-tok", .native, app: "com.exalandru.portal")
        env.free.value = 150_000
        await env.models.reload()
        env.models.select("Heart", .q6)
        env.models.get("Heart")
        guard case .issue(.notEnoughSpace(let needed, _, _))? = env.models.activities["Heart"] else {
            Issue.record("expected a space issue"); return
        }
        #expect(needed == 200_000)     // the tokenizer is already installed at native
    }

    @Test func acquireResolvesEachMemberAtItsOwnVariant() async throws {
        let env = try await makeHeart(); defer { env.cleanup() }
        let m = env.models
        m.select("Heart", .q6)
        m.get("Heart"); await m.waitForInstall()
        let lease = try await m.acquire(modelIds: ["heart-3b", "heart-tok"], variant: .q6)
        #expect(lease.heldCount == 2)
        #expect(FileManager.default.fileExists(atPath: try lease.url("heart-3b", .q6, "w.bin").path))
        #expect(FileManager.default.fileExists(atPath: try lease.url("heart-tok", .native, "w.bin").path))
        await lease.release()
        await #expect(throws: ModelAcquireError.notInstalled("Heart 3B")) {
            _ = try await m.acquire(modelIds: ["heart-3b"], variant: .q8)
        }
    }

    @Test func removeRemovesEachMemberAtTheVariantItIsInstalledAt() async throws {
        let env = try await makeHeart(); defer { env.cleanup() }
        let m = env.models
        m.select("Heart", .q6)
        m.get("Heart"); await m.waitForInstall()
        m.requestRemoval("Heart")
        let prompt = try #require(m.removalPrompt)
        #expect(prompt.variant == .q6 && prompt.bytesFreed == 202_000 && prompt.downloadBytes == 202_000)
        _ = try await m.confirmRemoval()
        let left = try await env.store.installs().requirements.filter { $0.app == "com.exalandru.qu" }
        #expect(left.isEmpty)
        #expect(m.row("Heart")?.installedVariant == nil)
        #expect(m.usedBytes == 0)
    }

    @Test func disjointMultiVariantMembersShowAnIssueAndInstallNothing() async throws {
        let env = try await makeHeart(); defer { env.cleanup() }
        let m = env.models
        let row = try #require(m.row("Disjoint"))
        #expect(row.variantConflict && row.variants.isEmpty && row.installedVariant == nil)
        #expect(m.activities["Disjoint"] == .issue(.noCommonVariant))
        m.get("Disjoint")
        #expect(!m.isInstalling)
        #expect(try await env.store.installs().requirements.isEmpty)
        #expect(m.activities["Disjoint"] == .issue(.noCommonVariant))
    }
}
