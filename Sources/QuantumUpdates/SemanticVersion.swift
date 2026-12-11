import Foundation

/// A semantic version (`1.1.0`, `v1.1.0-rc.1`, `3.1`): up to four numeric components, an optional pre-release
/// (`-rc.1`) and ignored build metadata (`+7`). Ordering follows semver 2.0: a pre-release sorts before its release
/// (`1.1.0-rc.1 < 1.1.0`), numeric identifiers sort numerically and before alphanumeric ones, a longer identifier list wins a tie.
public struct SemanticVersion: Sendable, Hashable, Comparable, CustomStringConvertible {
    public let core: [Int]
    public let preRelease: [String]
    public var isPreRelease: Bool { !preRelease.isEmpty }

    /// nil unless `string` is a version. A leading `v`/`V` is accepted (git tags).
    public init?(_ string: String) {
        var s = Substring(string.trimmingCharacters(in: .whitespacesAndNewlines))
        if let f = s.first, f == "v" || f == "V" { s = s.dropFirst() }
        if let plus = s.firstIndex(of: "+") { s = s[..<plus] }
        var pre: [String] = []
        if let dash = s.firstIndex(of: "-") {
            let tail = s[s.index(after: dash)...]
            pre = tail.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard !pre.isEmpty, pre.allSatisfy({ Self.isIdentifier($0) }) else { return nil }
            s = s[..<dash]
        }
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return nil }
        var numbers: [Int] = []
        for p in parts {
            guard !p.isEmpty, p.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), let n = Int(p) else { return nil }
            numbers.append(n)
        }
        self.core = numbers
        self.preRelease = pre
    }

    private static func isIdentifier(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2D }
    }

    private var trimmedCore: [Int] {
        var c = core
        while c.count > 1, c.last == 0 { c.removeLast() }
        return c
    }

    public var description: String {
        core.map(String.init).joined(separator: ".") + (preRelease.isEmpty ? "" : "-" + preRelease.joined(separator: "."))
    }

    public static func == (a: SemanticVersion, b: SemanticVersion) -> Bool { !(a < b) && !(b < a) }
    public func hash(into hasher: inout Hasher) { hasher.combine(trimmedCore); hasher.combine(preRelease) }

    public static func < (a: SemanticVersion, b: SemanticVersion) -> Bool {
        for i in 0..<max(a.core.count, b.core.count) {
            let p = i < a.core.count ? a.core[i] : 0, q = i < b.core.count ? b.core[i] : 0
            if p != q { return p < q }
        }
        switch (a.preRelease.isEmpty, b.preRelease.isEmpty) {
        case (true, true): return false
        case (false, true): return true
        case (true, false): return false
        case (false, false): break
        }
        for i in 0..<min(a.preRelease.count, b.preRelease.count) {
            let x = a.preRelease[i], y = b.preRelease[i]
            if x == y { continue }
            switch (Int(x), Int(y)) {
            case let (m?, n?): return m < n
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return x < y
            }
        }
        return a.preRelease.count < b.preRelease.count
    }

    /// The version this running build should be compared as: `CFBundleShortVersionString` (`1.1.0`) plus the build's `QuantumPrerelease`
    /// Info.plist key (`rc.1`; empty or absent for a final), i.e. `1.1.0-rc.1`. `CFBundleVersion` is a plain build number and plays no part.
    public static func running(shortVersion: String?, prerelease: String?) -> SemanticVersion? {
        guard let short = shortVersion.flatMap(SemanticVersion.init), !short.isPreRelease else { return nil }
        let tag = (prerelease ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if tag.isEmpty { return short }
        return SemanticVersion(short.description + "-" + tag) ?? short
    }
}
