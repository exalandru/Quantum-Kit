import Foundation

/// The model ids a rewriter job accepts. The id only names the job's model; the prompt format comes from the files (`PromptFormat.detect`).
public enum RewriterModelIds {
    /// The model id of a developer's custom rewriter folder (Settings → "Use custom rewriter").
    public static let custom = "custom-rewriter"
    /// The store model id of Stylus 4B, the default rewriter of both apps.
    public static let stylus = "stylus-4b"

    /// The ids a rewriter job accepts: Stylus (the store rewriter of both apps) and the custom folder.
    public static let accepted: [String] = [stylus, custom]
}
