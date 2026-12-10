import Foundation
import Testing
import QuantumStore

@Suite struct StoreLocationTests {
    private let home = URL(fileURLWithPath: "/tmp/quantumstore-tests-home", isDirectory: true)

    @Test func environmentOverrideWins() {
        let url = StoreLocation.resolve(environment: [StoreLocation.environmentKey: "/tmp/qs-override"], home: home)
        #expect(url.path == "/tmp/qs-override")
    }

    @Test func emptyOrAbsentEnvironmentUsesPerUserPath() {
        let expected = home.appendingPathComponent("Library/Application Support/com.exalandru.common").path
        #expect(StoreLocation.resolve(environment: [:], home: home).path == expected)
        #expect(StoreLocation.resolve(environment: [StoreLocation.environmentKey: ""], home: home).path == expected)
        #expect(StoreLocation.defaultRelativePath == "Library/Application Support/com.exalandru.common")
        #expect(!expected.contains("/Volumes/"))
    }

    @Test func resolveCreatesNothing() throws {
        let h = try freshDirectory()
        _ = StoreLocation.resolve(environment: [:], home: h)
        #expect(try FileManager.default.contentsOfDirectory(atPath: h.path).isEmpty)
    }
}

@Suite struct SymlinkedStoreRootTests {
    @Test func storeThroughSymlinkIsTheSameStore() async throws {
        let base = try freshDirectory()
        let real = base.appendingPathComponent("real", isDirectory: true)
        let link = base.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let viaReal = ModelStore(layout: StoreLayout(root: real))
        let viaLink = ModelStore(layout: StoreLayout(root: link))
        try await viaReal.open()
        try await viaLink.open()

        let fake = FakeTransport()
        let a = FileSpec(remote: "q8/w.bin", logical: "transformer/w.bin", component: "transformer", data: pattern(50_000, seed: 3))
        let lic = FileSpec(remote: "LICENSE", logical: "LICENSE", component: nil, data: Data("license".utf8))
        let built = try build(variants: [VariantSpec(variant: .q8, files: [a, lic])], into: fake)

        // Install through the symlink (renames a tmp file into blobs/), see it through the real path.
        _ = try await viaLink.install(entry: built.entry, variant: .q8, app: "app.a", minRelease: 1,
                                      transport: GuardTransport(fake: fake), acceptLicense: yes)
        let seen = try await viaReal.installs()
        #expect(seen.installed.count == 1 && seen.requirements.count == 1)
        let resolved = try await viaReal.resolve(modelId: "fake-model", variant: .q8, app: "app.a")
        #expect(try Data(contentsOf: resolved.url(for: a.logical)) == a.data)

        // GC through the symlink keeps what the other view requires.
        let report = try await viaLink.collectGarbage()
        #expect(report.removedBlobs.isEmpty && report.removedManifests.isEmpty)
        let again = try await viaReal.resolve(modelId: "fake-model", variant: .q8, app: "app.a")
        #expect(try Data(contentsOf: again.url(for: a.logical)) == a.data)

        // Install through the real path, resolve through the link.
        let fake2 = FakeTransport()
        let b = FileSpec(remote: "b.bin", logical: "b.bin", component: nil, data: pattern(20_000, seed: 9))
        let built2 = try build(modelId: "other-model", variants: [VariantSpec(variant: .q8, files: [b, lic])], into: fake2)
        _ = try await viaReal.install(entry: built2.entry, variant: .q8, app: "app.a", minRelease: 1,
                                      transport: GuardTransport(fake: fake2), acceptLicense: yes)
        let r2 = try await viaLink.resolve(modelId: "other-model", variant: .q8, app: "app.a")
        #expect(try Data(contentsOf: r2.url(for: b.logical)) == b.data)
        #expect(try await viaLink.installs().installed.count == 2)
        #expect(partFiles(StoreLayout(root: link)).isEmpty)
    }
}
