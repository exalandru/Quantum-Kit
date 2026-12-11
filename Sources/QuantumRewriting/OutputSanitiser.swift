import Foundation

/// The parts of reading a rewriter's reply that every engine shares: the single surrounding code fence and what must not be in a reply.
public enum OutputSanitiser {
    private static let surroundingFence = try! NSRegularExpression(pattern: #"^```[a-zA-Z0-9_-]*[ \t]*\r?\n([\s\S]*?)\r?\n```$"#)
    private static let inlineFence = try! NSRegularExpression(pattern: #"^```[a-zA-Z0-9_-]*[ \t]+([\s\S]*?)[ \t]*```$"#)

    /// Strips a single surrounding markdown code fence (a fenced block, or an inline one) if present, and trims whitespace.
    public static func stripSingleCodeFence(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let fullRange = NSRange(trimmed.startIndex ..< trimmed.endIndex, in: trimmed)
        for regex in [surroundingFence, inlineFence] {
            if let m = regex.firstMatch(in: trimmed, range: fullRange), m.numberOfRanges >= 2,
               let inner = Range(m.range(at: 1), in: trimmed)
            {
                return String(trimmed[inner]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return trimmed
    }

    /// Why a reply cannot be used as it stands: a `<think>` reasoning tag or a markdown code fence left in it; nil when it has neither.
    public static func leak(in text: String) -> String? {
        if text.contains("<think>") || text.contains("</think>") { return "output contains <think> reasoning tags" }
        if text.contains("```") { return "output contains markdown code fences" }
        return nil
    }
}
