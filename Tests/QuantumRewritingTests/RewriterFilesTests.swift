import Foundation
import Testing
@testable import QuantumRewriting

/// What a rewriter job must hold, how its files are flattened into one view folder, the draft-head rule and the quantization check.
struct RewriterFilesTests {
    private func scratch() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("qrw-files-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private func touch(_ dir: URL, _ name: String) throws -> URL {
        let u = dir.appendingPathComponent(name)
        try Data("x".utf8).write(to: u)
        return u
    }

    private func message(_ body: () throws -> Void) -> String {
        do { try body(); return "" } catch let e as RewriterError { return e.message } catch { return "\(error)" }
    }

    // old: QIS JobContractTests.testRewriterFixture (validate), QMC JobContractTests.testGoldenRequestEnhanceDecodesAndFlattensTheView
    @Test func aCompleteJobValidatesAndAnIncompleteOneNamesTheMissingFile() throws {
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let b = try touch(dir, "blob")
        var map: [String: URL] = [
            "model/config.json": b, "model/model-00001-of-00002.safetensors": b, "model/model-00002-of-00002.safetensors": b,
            "tokenizer/tokenizer.json": b, "tokenizer/tokenizer_config.json": b,
        ]
        try RewriterFiles.validate(map)
        #expect(try RewriterFiles.weightFiles(map).count == 2)
        map["tokenizer/tokenizer.json"] = nil
        #expect(message { try RewriterFiles.validate(map) } == "weights file missing from the job: tokenizer/tokenizer.json")
        map["tokenizer/tokenizer.json"] = dir.appendingPathComponent("gone")
        #expect(message { try RewriterFiles.validate(map) } == "weights file not on disk: tokenizer/tokenizer.json -> \(dir.path)/gone")
    }

    @Test func aJobWithoutWeightsIsRefused() throws {
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let b = try touch(dir, "blob")
        let map: [String: URL] = ["model/config.json": b, "tokenizer/tokenizer.json": b, "tokenizer/tokenizer_config.json": b]
        #expect(message { try RewriterFiles.validate(map) } == "weights files missing from the job: nothing under model/*.safetensors")
    }

    // old: QIS JobContractTests.testRewriterViewFlattensModelAndTokenizerAndRefusesNameCollisions, QMC testGoldenRequestEnhance... (collides)
    @Test func theViewFlattensModelAndTokenizerAndRefusesNameCollisions() throws {
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let b = try touch(dir, "blob")
        let ok: [String: URL] = [
            "model/config.json": b, "model/model-00001-of-00002.safetensors": b, "tokenizer/tokenizer.json": b,
            "tokenizer/tokenizer_config.json": b, "LICENSE": b,
        ]
        #expect(try RewriterFiles.viewLinks(ok).keys.sorted() == ["config.json", "model-00001-of-00002.safetensors", "tokenizer.json", "tokenizer_config.json"])
        #expect(try RewriterFiles.viewLinks(ok)["tokenizer.json"] == b)
        let clash: [String: URL] = ["model/config.json": b, "tokenizer/config.json": b]
        let m = message { _ = try RewriterFiles.viewLinks(clash) }
        #expect(m.contains("collides") && m.contains("config.json"))
    }

    // old: QIS JobContractTests.testRewriterDropsTheMTPDraftHeadShardAndItsIndex, QMC JobContractTests.testRewriterDropsTheMTPDraftHeadShardAndItsIndex
    @Test func theMTPDraftHeadShardAndItsIndexAreDropped() throws {
        let b = URL(fileURLWithPath: "/unused")
        let names: [String: [String]] = [
            "body": ["language_model.model.layers.0.mlp.up_proj.weight"],
            "head": ["language_model.mtp.pre_projection.weight", "language_model.mtp.model.norm.weight"],
            "mixed": ["language_model.mtp.model.norm.weight", "language_model.model.norm.weight"],
        ]
        func read(_ u: URL) throws -> [String] { names[u.lastPathComponent] ?? [] }
        let links: [String: URL] = [
            "config.json": b, "model-00001-of-00001.safetensors": URL(fileURLWithPath: "/s/body"),
            "model-mtp.safetensors": URL(fileURLWithPath: "/s/head"), "model.safetensors.index.json": b, "tokenizer.json": b,
        ]
        #expect(try RewriterFiles.withoutDraftHead(links, tensorNames: read).keys.sorted() == ["config.json", "model-00001-of-00001.safetensors", "tokenizer.json"])
        // no draft head: the index stays
        let plain = links.filter { $0.key != "model-mtp.safetensors" }
        #expect(try RewriterFiles.withoutDraftHead(plain, tensorNames: read).keys.sorted() == plain.keys.sorted())
        // a shard mixing head and backbone tensors is refused, not half-loaded
        let m = message { _ = try RewriterFiles.withoutDraftHead(["model-mtp.safetensors": URL(fileURLWithPath: "/s/mixed")], tensorNames: read) }
        #expect(m == "rewriter: model-mtp.safetensors mixes MTP draft-head and backbone tensors")
    }

    // old: QIS JobContractTests.testRewriterChecksQuantizationFactsFromTheHeadersOnly, QMC JobContractTests (verifyQuantization cases of the rewriter)
    @Test func theJobsQuantizationIsCheckedAgainstTheHeaders() throws {
        let shard = URL(fileURLWithPath: "/s/gemma")
        // an 8-bit group-64 projection: 128 inputs pack into 32 words of 4 values, 128 / 64 = 2 scale groups
        let shapes: [String: [Int]] = [
            "model.language_model.layers.0.self_attn.q_proj.weight": [64, 32],
            "model.language_model.layers.0.self_attn.q_proj.scales": [64, 2],
            "model.language_model.layers.0.self_attn.q_proj.biases": [64, 2],
            "model.embed_tokens.scales": [10, 1],
        ]
        let read: (URL) throws -> [String: [Int]] = { _ in shapes }
        try RewriterFiles.verifyQuantization([shard], bits: 8, groupSize: 64, tensorShapes: read)
        try RewriterFiles.verifyQuantization([shard], bits: 0, groupSize: 0, tensorShapes: read)   // not quantized: nothing to check
        #expect(message { try RewriterFiles.verifyQuantization([shard], bits: 4, groupSize: 64, tensorShapes: read) }
            == "rewriter: the job says 4-bit, group 64, but model.language_model.layers.0.self_attn.q_proj has packed [64, 32] and scales [64, 2]")
        #expect(!message { try RewriterFiles.verifyQuantization([shard], bits: 8, groupSize: 32, tensorShapes: read) }.isEmpty)
        #expect(message { try RewriterFiles.verifyQuantization([shard], bits: 8, groupSize: 64, tensorShapes: { _ in ["layers.0.w.weight": [4, 4]] }) }
            == "rewriter: the job says 8-bit, group 64, but the weights hold no quantized Linear")
    }
}
