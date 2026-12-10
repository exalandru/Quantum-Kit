import Foundation
import Testing
import QuantumStore
@testable import QuantumModels

/// Records what a fake converter did and decides how its next run ends.
final class ConverterScript: @unchecked Sendable {
    enum Mode { case succeed, failOnce, hangUntilCancelled, skipRegistration }
    private let lock = NSLock()
    private var _mode: Mode = .succeed
    private var _calls: [Variant] = []
    private var _entered = false
    var mode: Mode { get { lock.withLock { _mode } } set { lock.withLock { _mode = newValue } } }
    var calls: [Variant] { lock.withLock { _calls } }
    var entered: Bool { get { lock.withLock { _entered } } set { lock.withLock { _entered = newValue } } }
    func record(_ v: Variant) { lock.withLock { _calls.append(v) } }
}

struct FakeConversionError: Error, LocalizedError { var errorDescription: String? { "the converter broke" } }

/// Produces `conv` from the catalogue model `base` (its text encoder is a `from` component).
struct FakeConverter: LocalConverter {
    let script: ConverterScript
    var modelId = "conv"
    var displayName = "Converted"
    var license = CatalogueLicense(id: "conv-lic", name: "Conv Community License", acceptance: .clickThrough, label: "Not licensed everywhere.")
    var licenseURL: URL? = URL(string: "https://example.com/conv-license")
    var licenseText: String? = "CONV LICENSE TEXT"
    var variants: [Variant] = [.q8, .q6]
    static let ownData = MemoryCatalogue.pattern(50_000, seed: 77)

    func downloadBytes(for variant: Variant) -> Int64 { 200_000 }
    func producedBytes(for variant: Variant) -> Int64 { 60_000 }
    func dependencies(for variant: Variant) -> [LocalConversionDependency] { [.init(modelId: "base", variant: .native)] }

    func install(variant: Variant, progress: @escaping @Sendable (ConversionProgress) -> Void, context: LocalConversionContext) async throws {
        script.record(variant)
        progress(ConversionProgress(phase: .downloading, doneBytes: 100_000, totalBytes: 200_000))
        let w = try context.makeWriter()
        try w.append(Self.ownData)
        let file = try w.finish()
        progress(ConversionProgress(phase: .converting, doneBytes: 10_000, totalBytes: 60_000))
        script.entered = true
        switch script.mode {
        case .hangUntilCancelled:
            while true { try context.checkCancellation(); try await Task.sleep(for: .milliseconds(10)) }
        case .failOnce:
            script.mode = .succeed
            throw FakeConversionError()
        case .skipRegistration: return
        case .succeed: break
        }
        // The dependency's text encoder file, as its installed manifest lists it.
        let depRecord = try #require(try await context.store.installs().installed.first { $0.modelId == "base" })
        let depURL = context.store.layout.manifestURL(modelId: "base", variant: .native, release: depRecord.release)
        let dep = try ModelManifest.decode(from: try Data(contentsOf: depURL))
        let depFile = try #require(dep.components["text_encoder"]?.files.first)
        let from = FileEntry(path: depFile.path, bytes: depFile.bytes, sha256: depFile.sha256)   // a `from` file carries no `remote`
        let own = FileEntry(path: "transformer/own.bin", bytes: file.bytes, sha256: file.sha256)
        let manifest = ModelManifest(
            modelId: modelId, displayName: displayName, variant: variant, release: 1, origin: .localConversion,
            engine: Engine(family: "fake", formatVersion: 1, predicateVersion: 1),
            quantization: Quantization(recipe: "r", bits: 8, groupSize: 64, componentPrecision: [:]),
            provenance: Provenance(sources: [ProvenanceSource(repo: "org/upstream", revision: MemoryCatalogue.revision)], createdAt: "2026-12-05T00:00:00Z"),
            license: License(id: license.id, name: license.name ?? license.id, acceptance: license.acceptance, contentFilter: .none),
            requires: Requires(storeClient: 1),
            components: ["transformer": ComponentManifest(precision: .q8, files: [own]),
                         "text_encoder": ComponentManifest(precision: .fp16, files: [from],
                                                           from: ComponentSource(modelId: "base", variant: .native, release: depRecord.release))],
            files: [:], totalBytes: own.bytes + from.bytes)
        try await context.register(manifest: manifest, files: [own.path: file])
    }
}

@MainActor
@Suite(.serialized) struct LocalConversionTests {
    static let baseData = MemoryCatalogue.pattern(30_000, seed: 5)

    static func make(script: ConverterScript, free: Int64 = 10_000_000_000, withConverter: Bool = true) async throws -> Env {
        let reqs = AppRequirements(models: [
            AppRequirement(modelId: "conv", minRelease: 1, defaultVariant: .q8, optional: true, section: "Converted", role: "made on this Mac"),
            AppRequirement(modelId: "ghost", minRelease: 1, defaultVariant: .q8, optional: true, section: "Converted"),
        ])
        return try await Env.make(requirements: reqs, free: free, converters: withConverter ? [FakeConverter(script: script)] : []) { cat in
            try cat.add(modelId: "base", displayName: "Base", license: License(id: "apache", name: "Apache-2.0", acceptance: .none, contentFilter: .none),
                        variants: [.init(variant: .native, files: [
                            .init(remote: "base/te.bin", logical: "te.bin", component: "text_encoder", data: baseData)])])
        }
    }

    static var baseURL: String { MemoryCatalogue.fileURL("base/te.bin") }

    func partFiles(_ env: Env) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: env.layout.tmpDir.path)) ?? []).filter { $0.hasSuffix(".part") }
    }

    @Test func rowComesFromTheConverter() async throws {
        let env = try await Self.make(script: ConverterScript()); defer { env.cleanup() }
        let row = try #require(env.models.row("conv"))
        #expect(row.inCatalogue && row.isLocalConversion && row.title == "Converted" && row.role == "made on this Mac")
        #expect(row.variants == [.q8, .q6] && row.sizes[.q8] == 60_000 && row.downloadSizes[.q8] == 200_000)
        #expect(row.licenseNames == ["Conv Community License"] && row.installedVariant == nil)
        #expect(env.models.action(for: row) == .get)
    }

    @Test func licenseThenDependencyThenConverterThenInstalled() async throws {
        let script = ConverterScript()
        let env = try await Self.make(script: script); defer { env.cleanup() }
        let m = env.models
        m.get("conv")
        await env.waitFor { m.licenseRequest != nil }
        let req = try #require(m.licenseRequest)
        #expect(req.text == "CONV LICENSE TEXT" && req.content.converted && req.content.acceptTitle == "Accept & Convert")
        #expect(req.content.licenseName == "Conv Community License" && req.content.label == "Not licensed everywhere.")
        #expect(req.content.licenseURL?.absoluteString == "https://example.com/conv-license")
        // Nothing runs before the user accepts.
        #expect(!m.isInstalling && script.calls.isEmpty && env.transport.calls(to: Self.baseURL).isEmpty)
        let none = try await env.store.installs()
        #expect(none.installed.isEmpty && none.requirements.isEmpty)

        m.acceptLicense(); await m.waitForInstall()
        #expect(script.calls == [.q8])
        #expect(env.transport.calls(to: Self.baseURL).count == 1)           // the `from` dependency came through the catalogue path
        let installs = try await env.store.installs()
        let conv = try #require(installs.installed.first { $0.modelId == "conv" })
        #expect(conv.origin == .localConversion && conv.variant == .q8 && conv.licenseId == "conv-lic" && conv.licenseAcceptedAt != nil)
        #expect(installs.installed.map(\.modelId).sorted() == ["base", "conv"])
        #expect(installs.requirements.filter { $0.app == m.requirementKey }.map(\.modelId).sorted() == ["base", "conv"])
        #expect(m.row("conv")?.installedVariant == .q8 && m.activities["conv"] == nil)
        #expect(partFiles(env).isEmpty)
        // The result is a model like any other: leases resolve it, the shared dependency file is the same blob.
        let lease = try await m.acquire(modelIds: ["conv"], variant: .q8)
        let own = try lease.url("conv", .q8, "transformer/own.bin")
        #expect(try Data(contentsOf: own) == FakeConverter.ownData)
        #expect(try Data(contentsOf: try lease.url("conv", .q8, "te.bin")) == Self.baseData)
        await lease.release()
    }

    @Test func progressNamesTheConversionPhase() async throws {
        let script = ConverterScript(); script.mode = .hangUntilCancelled
        let env = try await Self.make(script: script); defer { env.cleanup() }
        let m = env.models
        m.get("conv"); await env.waitFor { m.licenseRequest != nil }
        m.acceptLicense()
        await env.waitFor { if case .downloading(let p)? = m.activities["conv"] { return p.phase == .converting } else { return false } }
        guard case .downloading(let p)? = m.activities["conv"] else { Issue.record("no progress"); return }
        #expect(p.phase == .converting && p.variant == .q8 && p.doneBytes == 10_000 && p.totalBytes == 60_000)
        m.cancel(); await m.waitForInstall()
    }

    @Test func cancelMidConversionLeavesNothing() async throws {
        let script = ConverterScript(); script.mode = .hangUntilCancelled
        let env = try await Self.make(script: script); defer { env.cleanup() }
        let m = env.models
        m.get("conv"); await env.waitFor { m.licenseRequest != nil }
        m.acceptLicense()
        await env.waitFor { script.entered }
        #expect(!partFiles(env).isEmpty)                                    // the converter's output is in tmp while it runs
        m.cancel(); await m.waitForInstall()
        let installs = try await env.store.installs()
        #expect(installs.installed.filter { $0.modelId == "conv" }.isEmpty)
        #expect(installs.requirements.filter { $0.modelId == "conv" }.isEmpty)   // no requirement recorded
        #expect(partFiles(env).isEmpty)                                     // tmp clean
        #expect(m.activities["conv"] == nil && m.row("conv")?.installedVariant == nil && !m.isInstalling)
        let blobsOfConv = (try? FileManager.default.contentsOfDirectory(atPath: env.layout.blobsDir.path)) ?? []
        #expect(!blobsOfConv.contains(String(CanonicalJSON.sha256Hex(FakeConverter.ownData).prefix(2))))
    }

    @Test func failureIsRetryable() async throws {
        let script = ConverterScript(); script.mode = .failOnce
        let env = try await Self.make(script: script); defer { env.cleanup() }
        let m = env.models
        m.get("conv"); await env.waitFor { m.licenseRequest != nil }
        m.acceptLicense(); await m.waitForInstall()
        #expect(m.activities["conv"] == .issue(.failed("the converter broke")))
        #expect(m.row("conv")?.installedVariant == nil && partFiles(env).isEmpty)
        #expect(try await env.store.installs().installed.filter { $0.modelId == "conv" }.isEmpty)
        // Retry = Get again: the dependency is already there, the converter runs again and succeeds.
        env.transport.resetCalls()
        m.get("conv")
        await env.waitFor { m.licenseRequest != nil }          // not accepted before: asked again
        m.acceptLicense(); await m.waitForInstall()
        #expect(m.activities["conv"] == nil && m.row("conv")?.installedVariant == .q8)
        #expect(script.calls == [.q8, .q8])
        #expect(env.transport.calls(to: Self.baseURL).isEmpty)
    }

    @Test func aConverterThatDoesNotRegisterIsAFailure() async throws {
        let script = ConverterScript(); script.mode = .skipRegistration
        let env = try await Self.make(script: script); defer { env.cleanup() }
        let m = env.models
        m.get("conv"); await env.waitFor { m.licenseRequest != nil }
        m.acceptLicense(); await m.waitForInstall()
        #expect(m.activities["conv"] == .issue(.failed(LocalConversionError.notRegistered("Converted").errorDescription!)))
        #expect(m.row("conv")?.installedVariant == nil && partFiles(env).isEmpty)
    }

    @Test func installedDependencyIsNotDownloadedAgain() async throws {
        let script = ConverterScript()
        let env = try await Self.make(script: script); defer { env.cleanup() }
        try await env.installForOtherApp("base", .native, app: SuiteApp.qu.bundleId)
        env.transport.resetCalls()
        let m = env.models
        m.get("conv"); await env.waitFor { m.licenseRequest != nil }
        m.acceptLicense(); await m.waitForInstall()
        #expect(m.row("conv")?.installedVariant == .q8)
        #expect(env.transport.calls(to: Self.baseURL).isEmpty)
        // The dependency is now also required by this app (the converted model needs it).
        #expect(try await env.store.installs().requirements.contains { $0.app == m.requirementKey && $0.modelId == "base" })
    }

    @Test func spaceCheckCountsDownloadAndProducedBytes() async throws {
        let script = ConverterScript()
        let env = try await Self.make(script: script, free: 250_000); defer { env.cleanup() }
        env.models.get("conv")
        // 200 000 download + 60 000 produced + 30 000 for the dependency = 290 000 > 250 000.
        guard case .issue(.notEnoughSpace(let needed, let free, _))? = env.models.activities["conv"] else { Issue.record("expected a space issue"); return }
        #expect(needed == 290_000 && free == 250_000 && env.models.licenseRequest == nil && script.calls.isEmpty)
    }

    @Test func removalOfTheConvertedModelFreesItsFile() async throws {
        let script = ConverterScript()
        let env = try await Self.make(script: script); defer { env.cleanup() }
        let m = env.models
        var released: [[String]] = []
        m.willRelease = { released.append($0) }
        m.get("conv"); await env.waitFor { m.licenseRequest != nil }
        m.acceptLicense(); await m.waitForInstall()
        m.requestRemoval("conv")
        let prompt = try #require(m.removalPrompt)
        #expect(prompt.title == "Converted" && prompt.downloadBytes == 200_000 && prompt.stillUsedBy.isEmpty)
        let result = try #require(try await m.confirmRemoval())
        #expect(released == [["conv"]])
        #expect(result.freedBytes == Int64(FakeConverter.ownData.count))     // its own file; the dependency's file stays (base is required)
        let installs = try await env.store.installs()
        #expect(installs.installed.map(\.modelId) == ["base"])
        #expect(!FileManager.default.fileExists(atPath: env.layout.manifestURL(modelId: "conv", variant: .q8, release: 1).path))
        #expect(m.row("conv")?.installedVariant == nil)
    }

    @Test func rowWithoutCatalogueEntryOrConverterIsNotInCatalogue() async throws {
        let env = try await Self.make(script: ConverterScript()); defer { env.cleanup() }
        let ghost = try #require(env.models.row("ghost"))
        #expect(!ghost.inCatalogue && !ghost.isLocalConversion)
        env.models.get("ghost")
        #expect(env.models.activities["ghost"] == .issue(.notInCatalogue) && !env.models.isInstalling && env.models.licenseRequest == nil)
        // Without the converter the converted model's row is not installable either.
        let bare = try await Self.make(script: ConverterScript(), withConverter: false); defer { bare.cleanup() }
        bare.models.get("conv")
        #expect(bare.models.activities["conv"] == .issue(.notInCatalogue))
    }

    @Test func missingDependencyIsAnIssueNotACrash() async throws {
        let script = ConverterScript()
        let reqs = AppRequirements(models: [AppRequirement(modelId: "conv", minRelease: 1, defaultVariant: .q8, optional: true)])
        let env = try await Env.make(requirements: reqs, converters: [FakeConverter(script: script)])   // catalogue lacks `base`
        defer { env.cleanup() }
        let m = env.models
        m.get("conv"); await env.waitFor { m.licenseRequest != nil }
        m.acceptLicense(); await m.waitForInstall()
        #expect(m.activities["conv"] == .issue(.failed(LocalConversionError.dependencyNotInCatalogue("base").errorDescription!)))
        #expect(script.calls.isEmpty)
    }
}
