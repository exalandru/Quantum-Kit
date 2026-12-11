import Foundation

/// What the engine needs of one model of a job, with no app type in it: the model id, its variant, the quantization and the logical-path
/// -> file map. Each app turns it into its own job type.
public struct RewriterWeights: Equatable, Sendable {
    public let modelId: String
    public let variant: String
    public let bits: Int
    public let groupSize: Int
    public let files: [String: String]

    public init(modelId: String, variant: String, bits: Int, groupSize: Int, files: [String: String]) {
        self.modelId = modelId
        self.variant = variant
        self.bits = bits
        self.groupSize = groupSize
        self.files = files
    }
}

/// The developer's custom rewriter folder (Settings → "Use custom rewriter"): any local MLX text-model folder, turned into the same job
/// shape the store produces. The engine detects the prompt format from the folder's `stylus.json` marker; the job's model id is
/// `RewriterModelIds.custom`. No store lease is involved: the folder is the job's files.
public enum CustomRewriterFolder {
    /// The tokenizer/template/generation files the job carries under `tokenizer/` (only the ones the folder has).
    static let tokenizerFileNames = ["tokenizer.json", "tokenizer_config.json", "chat_template.jinja", "generation_config.json"]
    /// The tokenizer files loading needs: a folder without them is refused.
    static let requiredTokenizerFileNames = ["tokenizer.json", "tokenizer_config.json"]
    /// The files that go under `model/` next to `config.json` and the weights (the index, the Stylus marker).
    static let extraModelFileNames = ["model.safetensors.index.json", StylusMarker.fileName]

    /// The job's weights for the folder: `model/config.json`, every `*.safetensors`, the safetensors index and the `stylus.json` marker
    /// under `model/`; `tokenizer/…` for the tokenizer files present. `bits` / `groupSize` are the folder `config.json`'s
    /// `quantization.bits` / `quantization.group_size` (0 / 0 when it carries none). A folder missing what loading needs throws.
    public static func weights(folder: URL) throws -> RewriterWeights {
        let path = folder.path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue,
              let names = try? FileManager.default.contentsOfDirectory(atPath: path)
        else {
            throw CustomRewriterFolderError.notAFolder(path)
        }
        guard names.contains("config.json") else { throw CustomRewriterFolderError.missingFile("config.json", inFolder: path) }
        let safetensors = names.filter { $0.hasSuffix(".safetensors") }.sorted()
        guard !safetensors.isEmpty else { throw CustomRewriterFolderError.missingFile("*.safetensors", inFolder: path) }
        for name in requiredTokenizerFileNames where !names.contains(name) {
            throw CustomRewriterFolderError.missingFile(name, inFolder: path)
        }

        // The quantization facts come from the folder's config.json; a folder without one is not quantized.
        var bits = 0, groupSize = 0
        if let data = try? Data(contentsOf: folder.appendingPathComponent("config.json")),
           let config = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let quantization = config["quantization"] as? [String: Any]
        {
            bits = (quantization["bits"] as? Int) ?? 0
            groupSize = (quantization["group_size"] as? Int) ?? 0
        }

        var files: [String: String] = ["model/config.json": folder.appendingPathComponent("config.json").path]
        for name in safetensors + names.filter({ extraModelFileNames.contains($0) }) {
            files["model/" + name] = folder.appendingPathComponent(name).path
        }
        for name in tokenizerFileNames where names.contains(name) {
            files["tokenizer/" + name] = folder.appendingPathComponent(name).path
        }
        let variant = bits > 0 ? "q\(bits)" : "native"
        return RewriterWeights(modelId: RewriterModelIds.custom, variant: variant, bits: bits, groupSize: groupSize, files: files)
    }
}

/// Why a custom rewriter folder cannot be used; the message is what Settings and the enhance note show.
public enum CustomRewriterFolderError: Error, LocalizedError, Equatable {
    case notAFolder(String)
    case missingFile(String, inFolder: String)

    public var errorDescription: String? {
        switch self {
        case .notAFolder(let path):
            return "The custom rewriter folder is not a folder: \(path)"
        case .missingFile(let name, let folder):
            return "The custom rewriter folder has no \(name): \(folder)"
        }
    }
}
