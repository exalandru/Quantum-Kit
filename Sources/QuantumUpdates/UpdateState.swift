import Foundation

/// What the update check remembers between launches. Local to the Mac, per app, never sent anywhere.
public protocol UpdateStateStore: AnyObject, Sendable {
    /// The user's switch; true by default.
    var enabled: Bool { get set }
    /// When the network was last asked (successfully or not): the once-a-day throttle.
    var lastAttempt: Date? { get set }
    /// Offer test versions (pre-releases, `rc`) too. By default (`DefaultsUpdateState`) a test version offers test versions and a final offers finals only; the user's choice wins.
    var testVersions: Bool { get set }
    /// Tags of the newest final release and of the newest release of any kind seen, so the notice survives launches without asking again.
    var latestStableTag: String? { get set }
    var latestTag: String? { get set }
    /// Tag the user dismissed; a newer tag shows the notice again.
    var dismissedTag: String? { get set }
}

/// `UserDefaults` of the running app (`com.exalandru.<app>`). Turn the check off by hand with
/// `defaults write com.exalandru.<app> quantum.updateCheck.enabled -bool NO`.
public final class DefaultsUpdateState: UpdateStateStore, @unchecked Sendable {
    public static let enabledKey = "quantum.updateCheck.enabled"
    public static let testVersionsKey = "quantum.updateCheck.testVersions"
    private let defaults: UserDefaults
    private let prereleaseBuild: Bool
    /// `prereleaseBuild`: the running build is itself a test version (`QuantumPrerelease` in its Info.plist). Someone running
    /// a release candidate is offered the next one; someone on a final is offered finals only. Either can change it.
    public init(defaults: UserDefaults = .standard, prereleaseBuild: Bool = DefaultsUpdateState.runningIsPrerelease()) {
        self.defaults = defaults; self.prereleaseBuild = prereleaseBuild
    }
    public static func runningIsPrerelease(bundle: Bundle = .main) -> Bool {
        !((bundle.object(forInfoDictionaryKey: "QuantumPrerelease") as? String) ?? "").isEmpty
    }

    public var enabled: Bool {
        get { defaults.object(forKey: Self.enabledKey) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Self.enabledKey) }
    }
    public var testVersions: Bool {
        get { defaults.object(forKey: Self.testVersionsKey) as? Bool ?? prereleaseBuild }
        set { defaults.set(newValue, forKey: Self.testVersionsKey) }
    }
    public var latestStableTag: String? {
        get { defaults.string(forKey: "quantum.updateCheck.latestStableTag") }
        set { defaults.set(newValue, forKey: "quantum.updateCheck.latestStableTag") }
    }
    public var lastAttempt: Date? {
        get { defaults.object(forKey: "quantum.updateCheck.lastAttempt") as? Date }
        set { defaults.set(newValue, forKey: "quantum.updateCheck.lastAttempt") }
    }
    public var latestTag: String? {
        get { defaults.string(forKey: "quantum.updateCheck.latestTag") }
        set { defaults.set(newValue, forKey: "quantum.updateCheck.latestTag") }
    }
    public var dismissedTag: String? {
        get { defaults.string(forKey: "quantum.updateCheck.dismissedTag") }
        set { defaults.set(newValue, forKey: "quantum.updateCheck.dismissedTag") }
    }
}

/// Nothing persisted: tests, and the fake-release seam (so a screenshot run never touches the user's defaults).
public final class MemoryUpdateState: UpdateStateStore, @unchecked Sendable {
    private let lock = NSLock()
    private var _enabled = true
    private var _lastAttempt: Date?
    private var _latestTag: String?
    private var _latestStableTag: String?
    private var _testVersions = true
    private var _dismissedTag: String?
    public init(enabled: Bool = true) { _enabled = enabled }

    public var enabled: Bool { get { lock.withLock { _enabled } } set { lock.withLock { _enabled = newValue } } }
    public var lastAttempt: Date? { get { lock.withLock { _lastAttempt } } set { lock.withLock { _lastAttempt = newValue } } }
    public var testVersions: Bool { get { lock.withLock { _testVersions } } set { lock.withLock { _testVersions = newValue } } }
    public var latestStableTag: String? { get { lock.withLock { _latestStableTag } } set { lock.withLock { _latestStableTag = newValue } } }
    public var latestTag: String? { get { lock.withLock { _latestTag } } set { lock.withLock { _latestTag = newValue } } }
    public var dismissedTag: String? { get { lock.withLock { _dismissedTag } } set { lock.withLock { _dismissedTag = newValue } } }
}
