import AppKit
import QuantumStore
import QuantumUI
import SwiftUI

/// One app of the Quantum suite: id, names, colour and icon. The single home of the suite icons
/// (`Resources/img/<id>.png`); the Portal and the in-app Models sheet both read them from here.
public struct SuiteApp: Identifiable, Hashable, Sendable {
    /// `qis qu qmc qme`: the `appId` of the Portal's `apps.json`.
    public let id: String
    /// Short name used in sentences and chips ("Upscaler").
    public let name: String
    public var fullName: String { "Quantum \(name)" }
    /// `com.exalandru.<id>`: the key the Portal records requirements under (`installs.json` `app`).
    public var bundleId: String { "com.exalandru.\(id)" }
    public var color: Color { Theme.suite(id) }
    /// The app's page on exalandru.com (`https://www.exalandru.com/quantum-upscaler`): where another app sends the user to
    /// download it (store-format spec, `apps.json` `website`).
    public var website: URL { URL(string: "https://www.exalandru.com/" + fullName.lowercased().replacingOccurrences(of: " ", with: "-"))! }

    public init(id: String, name: String) { self.id = id; self.name = name }

    public static let qis = SuiteApp(id: "qis", name: "Image Studio")
    public static let qu = SuiteApp(id: "qu", name: "Upscaler")
    public static let qmc = SuiteApp(id: "qmc", name: "Music Composer")
    public static let qme = SuiteApp(id: "qme", name: "Media Encoder")
    public static let all: [SuiteApp] = [.qis, .qu, .qmc, .qme]

    /// The app for an id (`qu`) or a bundle id / requirement key (`com.exalandru.qu`); nil for anything else.
    public static func lookup(_ key: String) -> SuiteApp? {
        all.first { $0.id == key || $0.bundleId == key }
    }

    /// The app's icon from this package's resources (never the installed bundle's icon).
    public static func icon(id: String) -> NSImage? {
        guard let url = Bundle.module.url(forResource: id, withExtension: "png", subdirectory: "img") else { return nil }
        return NSImage(contentsOf: url)
    }
    public var icon: NSImage? { Self.icon(id: id) }
}
