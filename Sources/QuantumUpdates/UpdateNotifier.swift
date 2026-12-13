import Foundation
import Observation

/// What an app's UI binds to: `available` is nil until a newer release is known. The app draws a small item when it is set and
/// calls `open` from its action; everything else (throttle, Portal-or-download-page choice, the off switch) is here.
@MainActor @Observable
public final class UpdateNotifier {
    public private(set) var available: AvailableUpdate?
    public let app: UpdateApp
    /// The Settings switch. Off: no request is made and nothing is shown; on again: the (daily) check runs.
    public var isEnabled: Bool {
        didSet {
            guard let checker, isEnabled != checker.enabled else { return }
            checker.enabled = isEnabled
            if isEnabled { runCheck() } else { available = nil }
        }
    }
    /// "Test versions": offer pre-releases (`rc`) as well as finals. On by default in v1. No request: the daily answer holds both channels.
    public var testVersions: Bool {
        didSet {
            guard let checker, testVersions != checker.testVersions else { return }
            checker.testVersions = testVersions
            available = checker.known().update
        }
    }
    private let checker: UpdateChecker?
    private let portal: PortalDetector
    @ObservationIgnored private var started = false

    public init(app: UpdateApp, checker: UpdateChecker?, portal: PortalDetector = .system()) {
        self.app = app; self.checker = checker; self.portal = portal; self.isEnabled = checker?.enabled ?? true; self.testVersions = checker?.testVersions ?? false
    }

    /// The notifier of the running app: the bundle's version, the app's `UserDefaults`, GitHub. With `QUANTUM_UPDATE_FAKE_LATEST=<tag>`
    /// it answers that tag from memory instead (test and screenshot seam; production never sets it). A bundle without a readable
    /// version (a `swift run` binary) never notifies.
    public static func standard(app: UpdateApp, bundle: Bundle = .main, environment: [String: String] = ProcessInfo.processInfo.environment) -> UpdateNotifier {
        let portal = PortalDetector.system(environment: environment)
        guard let running = SemanticVersion.running(shortVersion: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                                                    prerelease: bundle.object(forInfoDictionaryKey: "QuantumPrerelease") as? String) else {
            return UpdateNotifier(app: app, checker: nil, portal: portal)
        }
        if let fake = environment["QUANTUM_UPDATE_FAKE_LATEST"], !fake.isEmpty {
            return UpdateNotifier(app: app, checker: UpdateChecker(app: app, running: running, store: MemoryUpdateState(), http: FakeLatestHTTP(tag: fake)), portal: portal)
        }
        return UpdateNotifier(app: app, checker: UpdateChecker(app: app, running: running, store: DefaultsUpdateState()), portal: portal)
    }

    /// Shows what is already known at once, then lets the daily check run in the background. Call once at launch.
    public func start() {
        guard !started, let checker else { return }
        started = true
        available = checker.known().update
        runCheck()
    }

    private func runCheck() {
        guard let checker else { return }
        Task { [weak self] in
            let result = await checker.check()
            self?.available = result.update
        }
    }

    public var destination: UpdateDestination { UpdateDestination.choose(app: app, portal: portal) }

    /// Hides the notice for this release; a newer one shows it again.
    public func dismiss() {
        guard let available, let checker else { return }
        checker.dismiss(available)
        self.available = nil
    }
}
