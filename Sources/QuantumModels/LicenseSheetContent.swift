import Foundation
import QuantumStore

/// What the license sheet shows (decision D-g; mockup chips "License · published" / "· converted on this Mac").
public struct LicenseSheetContent: Sendable, Hashable {
    public var modelId: String
    public var displayName: String
    public var variant: Variant
    public var converted: Bool
    public var title: String
    public var licenseName: String
    public var label: String?
    public var restrictions: [String]
    /// Link to the license file in the model repository (the text is not available before the install).
    public var licenseURL: URL?
    public var checkboxText: String
    public var acceptTitle: String
    /// True when the sheet only shows the license of an installed model (button: Close).
    public var reviewOnly = false

    /// The acceptance sheet for the `acceptLicense` callback of `ModelStore.install`.
    public init(prompt: LicensePrompt, entry: CatalogueEntry) {
        let converted = entry.origin == .localConversion
        modelId = prompt.modelId
        displayName = prompt.displayName
        variant = prompt.variant
        self.converted = converted
        title = converted ? "Convert \(prompt.displayName) on this Mac" : "Get \(prompt.displayName)"
        licenseName = prompt.license.name
        label = prompt.license.label
        restrictions = prompt.license.restrictions ?? []
        licenseURL = Self.link(entry: entry, variant: prompt.variant, file: prompt.license.file)
        checkboxText = converted
            ? "I have read the \(prompt.license.name) and confirm I may use this model where I am."
            : "I have read the \(prompt.license.name) and will use this model only as it allows."
        acceptTitle = converted ? "Accept & Convert" : "Accept & Download"
    }

    /// Read-only view of the license of a catalogue model (hover overlay "License").
    public init(entry: CatalogueEntry, variant: Variant) {
        modelId = entry.modelId
        displayName = entry.displayName
        self.variant = variant
        converted = entry.origin == .localConversion
        title = entry.displayName
        licenseName = entry.license.name ?? entry.license.id
        label = entry.license.label
        restrictions = entry.license.restrictions ?? []
        licenseURL = Self.link(entry: entry, variant: variant, file: nil)
        checkboxText = ""
        acceptTitle = "Close"
        reviewOnly = true
    }

    /// `https://huggingface.co/<repo>/blob/<revision>/<file>` of the manifest's repository.
    static func link(entry: CatalogueEntry, variant: Variant, file: String?) -> URL? {
        guard let ref = entry.variants[variant.rawValue]?.manifest ?? entry.variants.values.compactMap(\.manifest).first
        else { return nil }
        var c = URLComponents()
        c.scheme = "https"
        c.host = "huggingface.co"
        c.percentEncodedPath = "/" + [ref.repo, "blob", ref.revision, file ?? "LICENSE"]
            .map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? $0 }.joined(separator: "/")
        return c.url
    }
}
