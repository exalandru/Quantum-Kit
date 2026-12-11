import Foundation
import Testing
@testable import QuantumRewriting

/// The tokenizer-check policy: strict loading AND the `tokenizer_class` guard.
struct TokenizerPolicyTests {
    private func scratch() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("qrw-tok-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    // old: QIS `strict: true` in TokenizerLoading (no test), now the one policy of both engines
    @Test func loadingIsStrict() { #expect(TokenizerPolicy.strict) }

    // old: QMC JobContractTests.testTokenizerIsBuiltFromTheFileMapWithoutAFolder (the tokenizer_class refusal)
    @Test func aConfigWithoutATokenizerClassIsRefusedNamingTheLogicalPath() {
        #expect(throws: RewriterError("planner/tokenizer_config.json has no tokenizer_class")) {
            try TokenizerPolicy.requireTokenizerClass(in: ["x": 1], named: "planner/tokenizer_config.json")
        }
        #expect(throws: RewriterError("planner/tokenizer_config.json has no tokenizer_class")) {
            try TokenizerPolicy.requireTokenizerClass(in: ["tokenizer_class": 3], named: "planner/tokenizer_config.json")
        }
        #expect((try? TokenizerPolicy.requireTokenizerClass(in: ["tokenizer_class": "PreTrainedTokenizer"], named: "t")) != nil)
    }

    // old: QIS JobContractTests.testTokenizerBuiltFromFilesWithoutAFolder / QMC (the "is not a JSON object" refusal)
    @Test func aFileThatIsNotAJSONObjectIsRefused() throws {
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let ok = dir.appendingPathComponent("ok"), list = dir.appendingPathComponent("list")
        try Data(#"{"a": 1}"#.utf8).write(to: ok)
        try Data("[1]".utf8).write(to: list)
        #expect(try TokenizerPolicy.jsonObject(at: ok, named: "tokenizer/tokenizer.json")["a"] as? Int == 1)
        #expect(throws: RewriterError("tokenizer/tokenizer.json is not a JSON object: \(list.path)")) {
            try TokenizerPolicy.jsonObject(at: list, named: "tokenizer/tokenizer.json")
        }
        #expect(throws: RewriterError.self) { try TokenizerPolicy.jsonObject(at: dir.appendingPathComponent("absent"), named: "x") }
    }
}
