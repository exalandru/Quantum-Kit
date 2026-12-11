import Foundation
import Testing
@testable import QuantumRewriting

/// The custom rewriter folder: the job it becomes (model id `custom-rewriter`, bits and group size from `config.json`, the logical paths the
/// engine reads) and the errors on a bad folder.
struct CustomRewriterFolderTests {
    /// A Stylus-shaped folder: quantized config, two shards, the index, the marker and the tokenizer files.
    private func folder(name: String = "stylus", quantization: String? = #""quantization": {"bits": 8, "group_size": 64}"#,
                        marker: Bool = true, missing: [String] = [], root: URL) throws -> URL {
        let d = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        var names = ["config.json", "model-00001-of-00002.safetensors", "model-00002-of-00002.safetensors", "model.safetensors.index.json",
                     "tokenizer.json", "tokenizer_config.json", "chat_template.jinja", "generation_config.json"]
        if marker { names.append("stylus.json") }
        for n in names where !missing.contains(n) {
            let data: Data
            if n == "config.json" {
                data = Data("{\"model_type\": \"gemma4\"\(quantization.map { ", " + $0 } ?? "")}".utf8)
            } else if n == "stylus.json" {
                data = Data(#"{"model":"stylus-4b","version":"1.5","promptFormat":1}"#.utf8)
            } else {
                data = Data("{}".utf8)
            }
            try data.write(to: d.appendingPathComponent(n))
        }
        return d
    }

    private func withRoot(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("qrw-folder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    // old: QIS CustomRewriterTests.testFolderBuildsTheStoreShapedJob, QMC CustomRewriterTests.testTheFolderBecomesTheStoreShapedJob
    @Test func theFolderBecomesTheStoreShapedJob() throws {
        try withRoot { root in
            let f = try folder(root: root)
            let w = try CustomRewriterFolder.weights(folder: f)
            #expect(w.modelId == "custom-rewriter")
            #expect(w.variant == "q8")
            #expect(w.bits == 8)
            #expect(w.groupSize == 64)
            let p = f.path
            #expect(w.files == [
                "model/config.json": "\(p)/config.json",
                "model/model-00001-of-00002.safetensors": "\(p)/model-00001-of-00002.safetensors",
                "model/model-00002-of-00002.safetensors": "\(p)/model-00002-of-00002.safetensors",
                "model/model.safetensors.index.json": "\(p)/model.safetensors.index.json",
                "model/stylus.json": "\(p)/stylus.json",
                "tokenizer/tokenizer.json": "\(p)/tokenizer.json",
                "tokenizer/tokenizer_config.json": "\(p)/tokenizer_config.json",
                "tokenizer/chat_template.jinja": "\(p)/chat_template.jinja",
                "tokenizer/generation_config.json": "\(p)/generation_config.json",
            ])
        }
    }

    // old: QIS CustomRewriterTests.testFolderWithoutMarkerAndOptionalFiles, QMC testAFolderWithoutMarkerOrQuantizationIsAnUnquantizedGemmaShapedJob
    @Test func aFolderWithoutMarkerOrQuantizationIsAnUnquantizedGenericJob() throws {
        try withRoot { root in
            let f = try folder(name: "plain", quantization: nil, marker: false,
                               missing: ["chat_template.jinja", "generation_config.json"], root: root)
            let w = try CustomRewriterFolder.weights(folder: f)
            #expect(w.variant == "native")
            #expect(w.bits == 0 && w.groupSize == 0)
            #expect(w.files["model/stylus.json"] == nil)
            #expect(Set(w.files.keys) == [
                "model/config.json", "model/model-00001-of-00002.safetensors", "model/model-00002-of-00002.safetensors",
                "model/model.safetensors.index.json", "tokenizer/tokenizer.json", "tokenizer/tokenizer_config.json",
            ])
        }
    }

    @Test func theIndexAndTheOptionalTokenizerFilesAreOnlyCarriedWhenPresent() throws {
        try withRoot { root in
            let f = try folder(name: "lean", missing: ["model.safetensors.index.json", "chat_template.jinja", "generation_config.json"], root: root)
            let w = try CustomRewriterFolder.weights(folder: f)
            #expect(Set(w.files.keys) == [
                "model/config.json", "model/model-00001-of-00002.safetensors", "model/model-00002-of-00002.safetensors",
                "model/stylus.json", "tokenizer/tokenizer.json", "tokenizer/tokenizer_config.json",
            ])
        }
    }

    // old: QIS CustomRewriterTests.testBadFoldersThrowClearErrors, QMC CustomRewriterTests.testABadFolderSaysWhy
    @Test func aBadFolderSaysWhy() throws {
        try withRoot { root in
            func error(_ f: URL) -> CustomRewriterFolderError? {
                do { _ = try CustomRewriterFolder.weights(folder: f); return nil } catch let e as CustomRewriterFolderError { return e } catch { return nil }
            }
            let gone = root.appendingPathComponent("missing")
            #expect(error(gone) == .notAFolder(gone.path))

            let file = root.appendingPathComponent("a-file.txt")
            try Data("x".utf8).write(to: file)
            #expect(error(file) == .notAFolder(file.path))

            let empty = root.appendingPathComponent("empty")
            try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
            #expect(error(empty) == .missingFile("config.json", inFolder: empty.path))

            let noWeights = try folder(name: "no-weights", missing: ["model-00001-of-00002.safetensors", "model-00002-of-00002.safetensors"], root: root)
            #expect(error(noWeights) == .missingFile("*.safetensors", inFolder: noWeights.path))

            let noTokenizer = try folder(name: "no-tokenizer", missing: ["tokenizer.json"], root: root)
            #expect(error(noTokenizer) == .missingFile("tokenizer.json", inFolder: noTokenizer.path))

            let noTokenizerConfig = try folder(name: "no-tokenizer-config", missing: ["tokenizer_config.json"], root: root)
            #expect(error(noTokenizerConfig) == .missingFile("tokenizer_config.json", inFolder: noTokenizerConfig.path))
        }
    }

    // old: QMC CustomRewriterTests.testTheErrorsSayWhatIsWrong
    @Test func theErrorsSayWhatIsWrong() {
        #expect(CustomRewriterFolderError.notAFolder("/x").errorDescription == "The custom rewriter folder is not a folder: /x")
        #expect(CustomRewriterFolderError.missingFile("config.json", inFolder: "/x").errorDescription == "The custom rewriter folder has no config.json: /x")
    }
}
