import Foundation

/// How a rewriter or model tokenizer is loaded from a job's files, the same in every engine: `strict` loading by swift-transformers'
/// data-based initializer AND a `tokenizer_class` in the config. Both checks apply; neither replaces the other.
public enum TokenizerPolicy {
    /// The `strict:` argument of `AutoTokenizer.from(tokenizerConfig:tokenizerData:strict:)`.
    public static let strict = true

    /// The JSON object in `url` (logical name `name`), or an error naming it.
    public static func jsonObject(at url: URL, named name: String) throws -> [String: Any] {
        guard let data = try? Data(contentsOf: url),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            throw RewriterError("\(name) is not a JSON object: \(url.path)")
        }
        return object
    }

    /// The class guard: `tokenizer_config.json` must name its `tokenizer_class` (the published ones do). `name` is its logical path.
    public static func requireTokenizerClass(in config: [String: Any], named name: String) throws {
        guard config["tokenizer_class"] is String else { throw RewriterError("\(name) has no tokenizer_class") }
    }
}
