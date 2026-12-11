import Foundation

/// The model ids a rewriter job accepts. The id only names the job's model; the prompt format comes from the files (`PromptFormat.detect`).
public enum RewriterModelIds {
    /// The model id of a developer's custom rewriter folder (Settings → "Use custom rewriter").
    public static let custom = "custom-rewriter"
    /// The model id of a published Stylus 4B.
    public static let stylus = "stylus-4b"

    /// The ids a rewriter job accepts: the app's store rewriter, the custom folder and Stylus.
    public static func accepted(storeModelId: String) -> [String] { [storeModelId, custom, stylus] }
}
