import Foundation

/// Fetch, parse, compare, throttle. Never throws and never reports an error: offline, rate-limited or unreadable answers
/// leave things as they were.
public struct UpdateChecker: Sendable {
    public static let interval: TimeInterval = 24 * 60 * 60

    public let app: UpdateApp
    public let running: SemanticVersion
    let store: any UpdateStateStore
    let http: any UpdateHTTP
    let now: @Sendable () -> Date
    let interval: TimeInterval

    public init(app: UpdateApp, running: SemanticVersion, store: any UpdateStateStore, http: any UpdateHTTP = URLSessionUpdateHTTP(),
                now: @escaping @Sendable () -> Date = { Date() }, interval: TimeInterval = UpdateChecker.interval) {
        self.app = app; self.running = running; self.store = store; self.http = http; self.now = now; self.interval = interval
    }

    /// The update to show, if any. Asks GitHub at most once per `interval` (a failed ask counts); between asks answers from the
    /// remembered tag. Nil when the check is off, nothing newer is known, or the user dismissed that tag.
    public func check() async -> UpdateAvailability {
        guard store.enabled else { return .none }
        let t = now()
        if let last = store.lastAttempt, last <= t, t.timeIntervalSince(last) < interval {
            return known()
        }
        store.lastAttempt = t
        var request = URLRequest(url: app.releasesURL, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("QuantumSuite/\(app.id)/\(running)", forHTTPHeaderField: "User-Agent")
        if let (data, response) = try? await http.fetch(request) {
            switch ReleaseAnswer.parse(status: response.statusCode, body: data) {
            case .releases(let stable, let newest): store.latestStableTag = stable?.tag; store.latestTag = newest?.tag
            case .unknown: break
            }
        }
        return known()
    }

    /// Without any network: the remembered newest release, if newer than this build and not dismissed.
    public func known() -> UpdateAvailability {
        guard store.enabled, let tag = store.testVersions ? store.latestTag : store.latestStableTag, let v = SemanticVersion(tag), v > running, tag != store.dismissedTag else { return .none }
        return .available(AvailableUpdate(version: v, tag: tag))
    }

    /// The user's on/off switch for the whole check.
    public var enabled: Bool { get { store.enabled } nonmutating set { store.enabled = newValue } }

    /// Whether test versions (pre-releases) are offered too.
    public var testVersions: Bool { get { store.testVersions } nonmutating set { store.testVersions = newValue } }

    public func dismiss(_ update: AvailableUpdate) { store.dismissedTag = update.tag }
}

public enum UpdateAvailability: Sendable, Equatable {
    case none
    case available(AvailableUpdate)
    public var update: AvailableUpdate? { if case .available(let u) = self { u } else { nil } }
}
