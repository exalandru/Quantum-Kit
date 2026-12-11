import Foundation
import Testing
@testable import QuantumUpdates

private func v(_ s: String) -> SemanticVersion { SemanticVersion(s)! }

@Suite struct SemanticVersionTests {
    @Test func parses() {
        #expect(SemanticVersion("v1.1.0-rc.1")?.description == "1.1.0-rc.1")
        #expect(SemanticVersion("3.1")?.core == [3, 1])
        #expect(SemanticVersion("1.2.3+45")?.description == "1.2.3")
        for bad in ["", "v", "1..2", "1.a", "x1.0", "1.0-", "1.0-rc..1", "1.2.3.4.5", "1.0 beta"] { #expect(SemanticVersion(bad) == nil, "\(bad)") }
    }

    @Test func ordersReleases() {
        #expect(v("1.10.0") > v("1.9.9"))
        #expect(v("1.0") == v("1.0.0"))
        #expect(v("2.0.0") > v("1.99.99"))
        #expect(v("v3.1.0") > v("3.0.0"))
    }

    @Test func ordersPreReleasesPerSemver() {
        let chain = ["1.0.0-alpha", "1.0.0-alpha.1", "1.0.0-alpha.beta", "1.0.0-beta", "1.0.0-beta.2", "1.0.0-beta.11", "1.0.0-rc.1", "1.0.0"].map(v)
        for i in 0..<chain.count - 1 { #expect(chain[i] < chain[i + 1], "\(chain[i]) < \(chain[i + 1])") }
        #expect(v("1.1.0-rc.2") > v("1.1.0-rc.1"))
        #expect(v("1.1.0-rc.1") < v("1.1.0"))
        #expect(v("1.1.0-rc.1") > v("1.0.9"))
        #expect(v("1.1.0-rc.1") == v("1.1.0-rc.1+build5"))
    }

    @Test func runningBuildOfAReleaseCandidateIsThePreRelease() {
        // Info.plist of an rc: CFBundleShortVersionString 1.1.0 + QuantumPrerelease rc.1: the final 1.1.0 is an update for it.
        #expect(SemanticVersion.running(shortVersion: "1.1.0", prerelease: "rc.1") == v("1.1.0-rc.1"))
        #expect(v("1.1.0") > SemanticVersion.running(shortVersion: "1.1.0", prerelease: "rc.1")!)
        #expect(v("1.1.0-rc.2") > SemanticVersion.running(shortVersion: "1.1.0", prerelease: "rc.1")!)
        // A final: the key is empty or absent.
        #expect(SemanticVersion.running(shortVersion: "3.0.0", prerelease: "") == v("3.0.0"))
        #expect(SemanticVersion.running(shortVersion: "3.0.0", prerelease: " ") == v("3.0.0"))
        #expect(SemanticVersion.running(shortVersion: "3.0.0", prerelease: nil) == v("3.0.0"))
        #expect(SemanticVersion.running(shortVersion: nil, prerelease: "rc.1") == nil)
        #expect(SemanticVersion.running(shortVersion: "dev", prerelease: nil) == nil)
    }
}

/// Counts requests and answers from a script.
private final class ScriptedHTTP: UpdateHTTP, @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    private var _requests: [URLRequest] = []
    let answer: @Sendable () throws -> (Int, String)
    init(_ answer: @escaping @Sendable () throws -> (Int, String)) { self.answer = answer }
    var count: Int { lock.withLock { _count } }
    var requests: [URLRequest] { lock.withLock { _requests } }
    func fetch(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { _count += 1; _requests.append(request) }
        let (status, body) = try answer()
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
    /// A `releases` list holding one release.
    static func release(_ tag: String, prerelease: Bool = false, draft: Bool = false, dmg: Bool = true) -> ScriptedHTTP {
        ScriptedHTTP { (200, "[" + entry(tag, prerelease: prerelease, draft: draft, dmg: dmg) + "]") }
    }
    static func list(_ entries: [String]) -> ScriptedHTTP { ScriptedHTTP { (200, "[" + entries.joined(separator: ",") + "]") } }
    static func entry(_ tag: String, prerelease: Bool = false, draft: Bool = false, dmg: Bool = true) -> String {
        #"{"tag_name":"\#(tag)","draft":\#(draft),"prerelease":\#(prerelease),"assets":[{"name":"\#(dmg ? "App-arm64.dmg" : "notes.txt")"}]}"#
    }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock(); private var t: Date
    init(_ t: Date = Date(timeIntervalSince1970: 1_800_000_000)) { self.t = t }
    var now: Date { lock.withLock { t } }
    func advance(_ s: TimeInterval) { lock.withLock { t = t.addingTimeInterval(s) } }
}

private func checker(_ running: String, http: ScriptedHTTP, clock: Clock = Clock(), store: MemoryUpdateState = MemoryUpdateState()) -> UpdateChecker {
    UpdateChecker(app: .qu, running: v(running), store: store, http: http, now: { clock.now })
}

@Suite struct UpdateCheckerTests {
    @Test func newerReleaseIsAvailableAndAsksTheRepositorysLatestRelease() async {
        let http = ScriptedHTTP.release("v1.2.0")
        let c = checker("1.1.0", http: http)
        #expect(await c.check().update?.version == v("1.2.0"))
        #expect(http.requests.first?.url?.absoluteString == "https://api.github.com/repos/exalandru/Quantum-Upscaler/releases?per_page=30")
    }

    @Test func sameOrOlderReleaseIsSilent() async {
        #expect(await checker("1.2.0", http: .release("v1.2.0")).check() == .none)
        #expect(await checker("1.3.0", http: .release("v1.2.0")).check() == .none)
    }

    @Test func releaseCandidateUserSeesTheFinalReleaseAndTheNextCandidate() async {
        let rc = SemanticVersion.running(shortVersion: "1.1.0", prerelease: "rc.1")!
        let c = UpdateChecker(app: .qme, running: rc, store: MemoryUpdateState(), http: ScriptedHTTP.release("v1.1.0"))
        #expect(await c.check().update?.tag == "v1.1.0")
        let c2 = UpdateChecker(app: .qme, running: rc, store: MemoryUpdateState(), http: ScriptedHTTP.release("v1.1.0-rc.2", prerelease: true))
        #expect(await c2.check().update?.tag == "v1.1.0-rc.2")
    }

    @Test func testVersionsAreOnByDefaultAndSwitchOffToFinalsOnly() async {
        let http = ScriptedHTTP.list([ScriptedHTTP.entry("v1.2.0-rc.1", prerelease: true), ScriptedHTTP.entry("v1.1.0"), ScriptedHTTP.entry("v1.0.0")])
        let store = MemoryUpdateState()
        #expect(store.testVersions)
        let c = checker("1.0.0", http: http, store: store)
        #expect(await c.check().update?.tag == "v1.2.0-rc.1")
        c.testVersions = false                     // no new request: the one answer holds both channels
        #expect(c.known().update?.tag == "v1.1.0")
        #expect(await c.check().update?.tag == "v1.1.0")
        #expect(http.count == 1)
        c.testVersions = true
        #expect(c.known().update?.tag == "v1.2.0-rc.1")
    }

    @Test func releaseCandidateUserWithTestVersionsOffSeesOnlyFinals() async {
        let rc = SemanticVersion.running(shortVersion: "1.1.0", prerelease: "rc.1")!
        let store = MemoryUpdateState(); store.testVersions = false
        let http = ScriptedHTTP.list([ScriptedHTTP.entry("v1.1.0-rc.2", prerelease: true), ScriptedHTTP.entry("v1.0.0")])
        #expect(await UpdateChecker(app: .qme, running: rc, store: store, http: http).check() == .none)
        let http2 = ScriptedHTTP.list([ScriptedHTTP.entry("v1.1.0-rc.2", prerelease: true), ScriptedHTTP.entry("v1.1.0")])
        let store2 = MemoryUpdateState(); store2.testVersions = false
        #expect(await UpdateChecker(app: .qme, running: rc, store: store2, http: http2).check().update?.tag == "v1.1.0")
    }

    @Test func listOrderDoesNotMatterAndTheNewestVersionWins() async {
        let http = ScriptedHTTP.list([ScriptedHTTP.entry("v1.9.0"), ScriptedHTTP.entry("v1.10.0"), ScriptedHTTP.entry("v1.2.0")])
        #expect(await checker("1.0.0", http: http).check().update?.tag == "v1.10.0")
    }

    @Test func draftAndMissingDiskImageAreNotReleases() async {
        #expect(await checker("1.0.0", http: .release("v2.0.0", draft: true)).check() == .none)
        #expect(await checker("1.0.0", http: .release("v2.0.0", dmg: false)).check() == .none)
        #expect(await checker("1.0.0", http: .release("nightly")).check() == .none)
    }

    @Test func asksAtMostOncePerDay() async {
        let http = ScriptedHTTP.release("v2.0.0"); let clock = Clock()
        let c = checker("1.0.0", http: http, clock: clock)
        #expect(await c.check().update != nil)
        clock.advance(3_600); #expect(await c.check().update != nil)
        clock.advance(86_400 - 3_600 - 1); #expect(await c.check().update != nil)
        #expect(http.count == 1)
        clock.advance(2); _ = await c.check()
        #expect(http.count == 2)
    }

    @Test func throttleSurvivesALaunchBecauseItLivesInTheStore() async {
        let store = MemoryUpdateState(); let clock = Clock(); let http = ScriptedHTTP.release("v2.0.0")
        _ = await checker("1.0.0", http: http, clock: clock, store: store).check()
        // "Next launch": a new checker over the same store shows the notice without a request.
        let again = checker("1.0.0", http: http, clock: clock, store: store)
        #expect(again.known().update?.tag == "v2.0.0")
        #expect(await again.check().update?.tag == "v2.0.0")
        #expect(http.count == 1)
    }

    @Test func clockSetBackDoesNotBlockTheCheckForever() async {
        let store = MemoryUpdateState(); let clock = Clock(); let http = ScriptedHTTP.release("v2.0.0")
        store.lastAttempt = clock.now.addingTimeInterval(10 * 86_400)
        _ = await checker("1.0.0", http: http, clock: clock, store: store).check()
        #expect(http.count == 1)
    }

    @Test func offlineAndErrorsAreSilentAndStillThrottled() async {
        let offline = ScriptedHTTP { throw URLError(.notConnectedToInternet) }
        let clock = Clock()
        let c = checker("1.0.0", http: offline, clock: clock)
        #expect(await c.check() == .none)
        #expect(await c.check() == .none)
        #expect(offline.count == 1)
        for status in [403, 429, 500, 503] {
            let http = ScriptedHTTP { (status, "{}") }
            #expect(await checker("1.0.0", http: http).check() == .none)
        }
        #expect(await checker("1.0.0", http: ScriptedHTTP { (200, "not json") }).check() == .none)
    }

    @Test func failureKeepsWhatWasKnownButNoReleaseForgetsIt() async {
        let store = MemoryUpdateState(); let clock = Clock()
        store.latestTag = "v2.0.0"; store.latestStableTag = "v2.0.0"
        let down = checker("1.0.0", http: ScriptedHTTP { throw URLError(.timedOut) }, clock: clock, store: store)
        #expect(await down.check().update?.tag == "v2.0.0")
        clock.advance(2 * 86_400)
        #expect(await checker("1.0.0", http: ScriptedHTTP { (404, "{}") }, clock: clock, store: store).check() == .none)
    }

    @Test func offSwitchMeansNoRequestAndNoNotice() async {
        let http = ScriptedHTTP.release("v2.0.0"); let store = MemoryUpdateState(enabled: false)
        store.latestTag = "v2.0.0"; store.latestStableTag = "v2.0.0"
        #expect(await checker("1.0.0", http: http, store: store).check() == .none)
        #expect(http.count == 0)
    }

    @Test func dismissingHidesThatReleaseOnly() async {
        let store = MemoryUpdateState(); let clock = Clock()
        let c = checker("1.0.0", http: .release("v2.0.0"), clock: clock, store: store)
        let u = await c.check().update!
        c.dismiss(u)
        #expect(c.known() == .none)
        store.latestTag = "v2.1.0"; store.latestStableTag = "v2.1.0"
        #expect(c.known().update?.tag == "v2.1.0")
    }

    @Test func fakeLatestSeamAnswersOffline() async {
        let c = UpdateChecker(app: .qis, running: v("1.0.0"), store: MemoryUpdateState(), http: FakeLatestHTTP(tag: "v9.9.9"))
        #expect(await c.check().update?.version == v("9.9.9"))
    }
}

@Suite struct PortalAndDestinationTests {
    @Test func destinationIsPortalWhenInstalledElseTheAppsPage() {
        #expect(UpdateDestination.choose(app: .qu, portal: .present) == .portal)
        #expect(UpdateDestination.choose(app: .qu, portal: .absent) == .downloadPage(URL(string: "https://www.exalandru.com/quantum-upscaler")!))
    }

    @Test func fakePortalEnvironmentOverridesTheSystemLookup() {
        #expect(PortalDetector.system(environment: ["QUANTUM_FAKE_PORTAL": "present"]).isInstalled())
        #expect(!PortalDetector.system(environment: ["QUANTUM_FAKE_PORTAL": "absent"]).isInstalled())
    }

    @Test func portalPageIsOneConstant() {
        #expect(QuantumPortal.pageURL.absoluteString == "https://exalandru.com/quantum-portal")
        #expect(QuantumPortal.bundleId == "com.exalandru.portal")
    }

    @Test func everyAppHasItsRepositoryAndPage() {
        #expect(UpdateApp.all.map(\.repo) == ["Quantum-Image-Studio", "Quantum-Upscaler", "Quantum-Music-Composer", "Quantum-Media-Encoder"])
        #expect(UpdateApp.all.allSatisfy { $0.downloadPage.host == "www.exalandru.com" })
    }

    @MainActor @Test func notifierShowsFakeReleaseOnceAndHonoursTheSwitch() async throws {
        let store = MemoryUpdateState()
        let checker = UpdateChecker(app: .qme, running: v("1.0.0"), store: store, http: FakeLatestHTTP(tag: "v2.0.0"))
        let n = UpdateNotifier(app: .qme, checker: checker, portal: .absent)
        #expect(n.available == nil)
        n.start()
        for _ in 0..<100 where n.available == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(n.available?.tag == "v2.0.0")
        #expect(n.destination == .downloadPage(UpdateApp.qme.downloadPage))
        n.isEnabled = false
        #expect(n.available == nil && !store.enabled)
        n.isEnabled = true
        for _ in 0..<100 where n.available == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(n.available != nil)
        n.dismiss()
        #expect(n.available == nil)
    }

    @MainActor @Test func notifierWithoutAReadableVersionNeverNotifies() {
        let bundle = Bundle(for: BundleToken.self)   // the test bundle has no short version string we control; use an empty dict
        let n = UpdateNotifier.standard(app: .qis, bundle: bundle, environment: [:])
        n.start()
        #expect(n.available == nil)
    }
}
private final class BundleToken {}
