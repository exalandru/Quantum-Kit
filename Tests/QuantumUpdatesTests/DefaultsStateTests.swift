import Foundation
import Testing
@testable import QuantumUpdates

@Suite struct DefaultsStateTests {
    /// What a user who never opened Settings gets (the real `UserDefaults` of a throwaway suite, never the app's own).
    @Test func testVersionsAreOffUntilTheUserTurnsThemOn() throws {
        let name = "com.exalandru.tests.updates.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let state = DefaultsUpdateState(defaults: defaults)
        #expect(state.testVersions == false, "a stable build offers finals only by default")
        #expect(state.enabled == true)
        state.testVersions = true
        #expect(DefaultsUpdateState(defaults: defaults).testVersions == true)
        state.testVersions = false
        #expect(DefaultsUpdateState(defaults: defaults).testVersions == false)
    }
}
