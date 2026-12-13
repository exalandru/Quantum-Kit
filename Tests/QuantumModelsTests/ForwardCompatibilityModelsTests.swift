import Foundation
import Testing
import QuantumStore
@testable import QuantumModels

// Lot K at the controller: what the Models sheet knows about a catalogue it can only partly read, which volume it measures,
// and how a failed download is worded and routed.

private func catalogueURL() throws -> String {
    let c = CatalogueClient()
    return try HuggingFaceURL.resolveDataset(repo: c.repo, revision: c.revision, path: c.path).absoluteString
}

/// Hand-written catalogue bytes of a newer writer, made canonical (sorted keys, no whitespace) without going through the typed encoder.
private func canonical(_ json: String) throws -> Data { CanonicalJSON.encode(try JSONValue(jsonData: Data(json.utf8))) }

/// Forwards to the in-memory transport, but a blob download (`*.bin`) ends with the given HTTP status.
private struct BlobStatusTransport: BlobTransport {
    let inner: MemoryTransport
    let status: Int
    func fetch(_ url: URL, from offset: Int64) async throws -> TransportResponse {
        if url.lastPathComponent.hasSuffix(".bin") { throw StoreError.http(status) }
        return try await inner.fetch(url, from: offset)
    }
}

private final class Recorder: @unchecked Sendable {
    private let lock = NSLock(); private var urls: [URL] = []
    func add(_ u: URL) { lock.withLock { urls.append(u) } }
    var all: [URL] { lock.withLock { urls } }
}

private func same(_ a: URL, _ b: URL) -> Bool {
    a.resolvingSymlinksInPath().standardizedFileURL.path == b.resolvingSymlinksInPath().standardizedFileURL.path
}

@MainActor
@Suite struct ForwardCompatibilityModelsTests {
    @Test func theSheetCountsTheModelsItCannotReadAndSaysSo() async throws {
        let env = try await Env.make(); defer { env.cleanup() }
        let m = env.models
        #expect(m.skippedModelCount == 0 && m.newerVersionNotice == nil)
        env.transport.register(try catalogueURL(), try canonical("""
        {"schema":"quantum-catalog/1.1","sequence":500,"generatedAt":"2027-02-01T00:00:00Z","models":[
          {"modelId":"alpha","displayName":"Alpha","origin":"published","license":{"id":"apache","acceptance":"none"},"release":1,
           "variants":{"q8":{"totalBytes":400000},"q6":{"totalBytes":400000},"q4":{"totalBytes":400000}}},
          {"modelId":"newer-one","displayName":"Newer","origin":"published","license":{"id":"x","acceptance":"gated-v2"},"release":1,
           "variants":{"q8":{"totalBytes":1}}},
          {"modelId":"newer-two","displayName":"Newer two","origin":"published","license":{"id":"x","acceptance":"none"},"release":1,
           "variants":{"q5":{"totalBytes":1}}}]}
        """))
        await m.refreshCatalogue()
        #expect(m.reachability == .online && m.canDownload && !m.updateRequired)
        #expect(m.skippedModelCount == 2)
        #expect(m.newerVersionNotice == "2 models need a newer version of \(m.app.name).")
        #expect(m.catalogue?.models.map(\.modelId) == ["alpha"])
        #expect(AppModels.newerVersionLine(count: 1, appName: "Quantum Upscaler") == "1 model needs a newer version of Quantum Upscaler.")
        #expect(AppModels.newerVersionLine(count: 0, appName: "x") == nil)
    }

    @Test func aNewerCatalogueMajorIsAnUpdateNoticeNotOfflineAndGetStaysOff() async throws {
        let env = try await Env.make(); defer { env.cleanup() }
        let m = env.models
        env.transport.register(try catalogueURL(), try canonical(
            #"{"schema":"quantum-catalog/2","sequence":600,"generatedAt":"2027-03-01T00:00:00Z","entries":[]}"#))
        await m.refreshCatalogue()
        #expect(m.reachability == .online, "the server answered: this is not offline")
        #expect(m.updateRequired && !m.canDownload)
        let text = try #require(m.updateRequiredText)
        #expect(text.contains("cannot read the model catalogue any more") && text.contains("Update \(m.app.name)"))
        #expect(m.catalogueError == text)
        #expect(m.row("alpha")?.inCatalogue == true, "the cached catalogue still lists what it listed")
        m.get("alpha")
        #expect(!m.isInstalling)
        // A catalogue this app can read again lifts the notice.
        try env.cat.publish()
        await m.refreshCatalogue()
        #expect(!m.updateRequired && m.canDownload && m.catalogueError == nil)
    }

    @Test func aStoreThatNeedsANewerAppIsAnUpdateNoticeToo() async throws {
        let env = try await Env.make(); defer { env.cleanup() }
        let json = try Data(contentsOf: env.layout.storeJSON)
        guard case .object(var o) = try JSONValue(jsonData: json) else { Issue.record("store.json is not an object"); return }
        o["minClient"] = .int(Int64(StoreClient.version + 1))
        try CanonicalJSON.encode(.object(o)).write(to: env.layout.storeJSON)
        await env.models.reload()
        #expect(env.models.updateRequired && !env.models.canDownload)
        #expect(env.models.updateRequiredText?.contains("needs a newer version of \(env.models.app.name)") == true)
        try json.write(to: env.layout.storeJSON)
        await env.models.reload()
        #expect(!env.models.updateRequired && env.models.canDownload)
    }

    @Test func freeSpaceAndVolumeAreThoseOfTheBlobRootAfterTheBlobsMoved() async throws {
        let env = try await Env.make(); defer { env.cleanup() }
        let moved = FileManager.default.temporaryDirectory.appendingPathComponent("qm-moved-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: moved) }
        let asked = Recorder()
        let m = AppModels(app: .qu, requirements: Env.requirements(), store: env.store, transport: env.transport,
                          freeSpace: { asked.add($0); return 123 })
        await m.reload()
        #expect(!asked.all.isEmpty && asked.all.allSatisfy { same($0, env.layout.root) })
        // Another app moves the blobs: this controller has not touched the store since, yet its next reload follows the move.
        let other = ModelStore(layout: StoreLayout(root: env.layout.root), bundleId: "com.exalandru.portal")
        try await other.relocateBlobs(to: moved)
        let before = asked.all.count
        await m.reload()
        let after = Array(asked.all.dropFirst(before))
        #expect(!after.isEmpty && after.allSatisfy { same($0, moved) }, "asked: \(after.map(\.path))")
        #expect(!after.contains { same($0, env.layout.root) })
        #expect(m.freeBytes == 123)
    }

    @Test func theVolumeFunctionAsksTheBlobRootAndNothingElse() {
        let layout = StoreLayout(root: URL(fileURLWithPath: "/tmp/meta", isDirectory: true),
                                 blobRoot: URL(fileURLWithPath: "/Volumes/Big/blobs", isDirectory: true))
        let asked = Recorder()
        let r = AppModels.blobVolume(layout: layout, freeSpace: { asked.add($0); return 7 }, volumeName: { asked.add($0); return "Big" })
        #expect(r.free == 7 && r.name == "Big")
        #expect(asked.all == [layout.blobRoot, layout.blobRoot])
    }

    @Test func aFailureIsWordedByWhereItHappened() {
        let dropped = URLError(.networkConnectionLost)
        let download = AppModels.describe(dropped, appName: "App", context: .download)
        #expect(download.contains("connection dropped") && download.contains("Get") && !download.contains("catalogue"))
        let catalogue = AppModels.describe(URLError(.notConnectedToInternet), appName: "App", context: .catalogue)
        #expect(catalogue.contains("No connection to the model catalogue"))
        #expect(AppModels.describe(StoreError.http(404), appName: "App", context: .catalogue).contains("catalogue"))
        #expect(AppModels.describe(StoreError.notEnoughSpace(needed: nil, free: nil, volume: "Disk")).contains("Disk"))
        #expect(AppModels.describe(StoreError.updateRequired(.schema("quantum-catalog/2")), appName: "Quantum Upscaler")
            .contains("Update Quantum Upscaler"))
        #expect(!AppModels.describe(FormatError.malformed("typeMismatch(Swift.Int)")).contains("typeMismatch"))
    }

    @Test func onlyA401OrAGatedModels403AsksForTheSignIn() {
        let f = { (code: Int, gated: Bool) in AppModels.installFailure(StoreError.http(code), gated: gated, appName: "App") }
        #expect(f(401, false) == .signIn && f(401, true) == .signIn)
        #expect(f(403, true) == .signIn)
        for (code, word) in [(403, "refused"), (404, "no longer available"), (429, "busy"), (503, "problem")] {
            guard case .message(let text) = f(code, false) else { Issue.record("\(code) must not open the sign-in sheet"); continue }
            #expect(text.contains(word), "\(code): \(text)")
        }
    }

    @Test func aPublicModelsForbiddenDownloadShowsASentenceNotTheSignInSheet() async throws {
        let env = try await Env.make(); defer { env.cleanup() }
        let m = AppModels(app: .qu, requirements: Env.requirements(), store: env.store,
                          transport: BlobStatusTransport(inner: env.transport, status: 403), freeSpace: { _ in 10_000_000_000 })
        await m.start()
        m.get("alpha")                       // acceptance: none
        await m.waitForInstall()
        #expect(m.licenseRequest == nil)
        guard case .issue(.failed(let text))? = m.activities["alpha"] else { Issue.record("expected a failure on the row"); return }
        #expect(text.contains("refused") && !text.contains("("))
    }

    @Test func aGatedModelsForbiddenDownloadAsksForTheSignIn() async throws {
        let env = try await Env.make(); defer { env.cleanup() }
        let m = AppModels(app: .qu, requirements: Env.requirements(), store: env.store,
                          transport: BlobStatusTransport(inner: env.transport, status: 403), freeSpace: { _ in 10_000_000_000 })
        await m.start()
        m.get("gated")                       // click-through
        await env.waitFor { m.licenseRequest != nil }
        m.acceptLicense()
        await m.waitForInstall()
        let request = try #require(m.licenseRequest)
        #expect(request.needsHFSignIn)
    }
}
