import Foundation
import Testing
@testable import QuantumUpdates

private final class BundleProbe {}

@Suite struct DefaultsStateTests {
    /// What a user who never opened Settings gets (the real `UserDefaults` of a throwaway suite, never the app's own).
    @Test func testVersionsFollowTheKindOfBuildUntilTheUserChooses() throws {
        let name = "com.exalandru.tests.updates.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(DefaultsUpdateState(defaults: defaults, prereleaseBuild: true).testVersions == true, "a release candidate offers the next one")
        let state = DefaultsUpdateState(defaults: defaults, prereleaseBuild: false)
        #expect(state.testVersions == false, "a final offers finals only by default")
        #expect(state.enabled == true)
        state.testVersions = true
        #expect(DefaultsUpdateState(defaults: defaults, prereleaseBuild: false).testVersions == true)
        state.testVersions = false
        #expect(DefaultsUpdateState(defaults: defaults, prereleaseBuild: true).testVersions == false, "a stored choice wins")
        #expect(DefaultsUpdateState.runningIsPrerelease(bundle: Bundle(for: BundleProbe.self)) == false, "no marker: a final")
    }
}
