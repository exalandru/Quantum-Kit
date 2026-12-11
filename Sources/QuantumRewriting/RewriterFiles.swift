import Foundation

/// What a rewriter job's files must hold and how they become the one folder mlx-swift-lm loads from. Pure logic over the job's
/// logical-path map (`[logical path: file]`); the engines pass their `ModelFiles.map` and a safetensors header reader.
public enum RewriterFiles {
    /// The files of a store job a rewriter needs besides its weights.
    static let requiredFiles = ["model/config.json", "tokenizer/tokenizer.json", "tokenizer/tokenizer_config.json"]
    /// The checkpoint prefix of an MTP draft head (oMLX oQ `-mtp` builds: `language_model.mtp.*` in `model-mtp.safetensors`).
    static let draftHeadPrefix = "language_model.mtp."

    /// The file for `logical`; a path the job did not give, or one that is not on disk, is an error naming the LOGICAL path.
    static func url(_ map: [String: URL], _ logical: String) throws -> URL {
        guard let u = map[logical] else { throw RewriterError("weights file missing from the job: \(logical)") }
        guard FileManager.default.fileExists(atPath: u.path) else {
            throw RewriterError("weights file not on disk: \(logical) -> \(u.path)")
        }
        return u
    }

    /// The `*.safetensors` files under `model/`, sorted by logical path; at least one.
    public static func weightFiles(_ map: [String: URL]) throws -> [URL] {
        let found = map.filter { $0.key.hasPrefix("model/") && $0.key.hasSuffix(".safetensors") }.sorted { $0.key < $1.key }
        guard !found.isEmpty else { throw RewriterError("weights files missing from the job: nothing under model/*.safetensors") }
        return try found.map { try url(map, $0.key) }
    }

    /// What the files of a store job must hold: config, tokenizer files and at least one weights shard.
    public static func validate(_ map: [String: URL]) throws {
        for f in requiredFiles { _ = try url(map, f) }
        _ = try weightFiles(map)
    }

    /// What the view directory holds: `model/*` and `tokenizer/*` flattened into one folder, each name linked to the job's file.
    public static func viewLinks(_ map: [String: URL]) throws -> [String: URL] {
        var links: [String: URL] = [:]
        for prefix in ["model/", "tokenizer/"] {
            for (logical, file) in map.filter({ $0.key.hasPrefix(prefix) }).sorted(by: { $0.key < $1.key }) {
                let name = String(logical.dropFirst(prefix.count))
                guard links[name] == nil else {
                    throw RewriterError("\(logical) collides with another file of the rewriter view (\(name))")
                }
                links[name] = file
            }
        }
        return links
    }

    /// The rewriter decodes without speculation, and mlx-swift-lm's Gemma 4 refuses `mtp` keys, so draft-head shards are dropped. The
    /// safetensors index then names a missing file, so it goes too: the loader falls back to the `model*` shards. A shard mixing
    /// draft-head and backbone tensors is refused rather than half-loaded. `tensorNames` reads a shard's header only.
    public static func withoutDraftHead(_ links: [String: URL], tensorNames: (URL) throws -> [String]) throws -> [String: URL] {
        var kept = links
        var dropped = false
        for (name, url) in links where name.hasSuffix(".safetensors") {
            let names = try tensorNames(url)
            let head = names.filter { $0.hasPrefix(draftHeadPrefix) }.count
            if head == 0 { continue }
            guard head == names.count else { throw RewriterError("rewriter: \(name) mixes MTP draft-head and backbone tensors") }
            kept[name] = nil
            dropped = true
        }
        if dropped { kept["model.safetensors.index.json"] = nil }
        return kept
    }

    /// The job's `bits` / `groupSize` against one `.scales` tensor and its `.weight` sibling of the first shard that has one, read from the
    /// safetensors headers only (`tensorShapes` returns name -> shape; no tensor is loaded). Zero bits means not quantized: nothing to check.
    public static func verifyQuantization(_ files: [URL], bits: Int, groupSize: Int, tensorShapes: (URL) throws -> [String: [Int]]) throws {
        guard bits > 0 else { return }
        for f in files {
            let shapes = try tensorShapes(f)
            // a projection of a transformer layer (the embedding table may be quantized differently)
            let candidates = shapes.keys
                .filter { $0.hasSuffix(".scales") && $0.contains(".layers.") && shapes[String($0.dropLast(7)) + ".weight"] != nil }
                .sorted()
            guard let sc = candidates.first else { continue }
            let scales = shapes[sc]!, packed = shapes[String(sc.dropLast(7)) + ".weight"]!
            guard let sl = scales.last, let pl = packed.last, (pl * 32) % bits == 0, sl * groupSize == pl * 32 / bits else {
                throw RewriterError(
                    "rewriter: the job says \(bits)-bit, group \(groupSize), but \(sc.dropLast(7)) has packed \(packed) and scales \(scales)"
                )
            }
            return
        }
        throw RewriterError("rewriter: the job says \(bits)-bit, group \(groupSize), but the weights hold no quantized Linear")
    }
}
