import CoreServices
import Foundation

/// What the suite apps know about Quantum Portal: one place for its bundle id, its public page and the "is it installed" test.
public enum QuantumPortal {
    public static let bundleId = "com.exalandru.portal"
    /// The page every "Optional · Quantum Portal" link opens. The single constant of the URL.
    public static let pageURL = URL(string: "https://exalandru.com/quantum-portal")!
    /// Text of the quiet link shown in the Models sheet when Portal is absent.
    public static let optionalLinkTitle = "Optional · Quantum Portal"
}

/// Answers "is Quantum Portal installed?". Injected so tests and screenshots choose the answer.
public struct PortalDetector: Sendable {
    public let isInstalled: @Sendable () -> Bool
    public init(_ isInstalled: @escaping @Sendable () -> Bool) { self.isInstalled = isInstalled }

    public static let present = PortalDetector { true }
    public static let absent = PortalDetector { false }

    /// Launch Services lookup by bundle id. `QUANTUM_FAKE_PORTAL=present|absent` overrides it: a test and screenshot seam,
    /// unset in production.
    public static func system(environment: [String: String] = ProcessInfo.processInfo.environment) -> PortalDetector {
        switch environment["QUANTUM_FAKE_PORTAL"] {
        case "present": return .present
        case "absent": return .absent
        default:
            return PortalDetector {
                let urls = LSCopyApplicationURLsForBundleIdentifier(QuantumPortal.bundleId as CFString, nil)?.takeRetainedValue() as? [URL]
                return !(urls ?? []).isEmpty
            }
        }
    }
}
