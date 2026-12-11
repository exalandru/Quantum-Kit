import Foundation
import Testing
@testable import QuantumRewriting

/// The shared reading of a rewriter's reply: the single surrounding code fence and the leaks that make a reply unusable.
struct OutputSanitiserTests {
    // old: QIS RewriteGuaranteesTests.testStripSingleCodeFenceTable
    @Test func aSingleSurroundingFenceIsStrippedAndTheTextTrimmed() {
        let cases: [(input: String, expected: String)] = [
            ("plain text prompt", "plain text prompt"),
            ("  padded text  \n", "padded text"),
            ("```json\n{\"a\":1}\n```", "{\"a\":1}"),
            ("```\nA warm sunlit wooden table.\n```", "A warm sunlit wooden table."),
            ("```JSON\r\n{\"high_level_description\":\"test\"}\r\n```", "{\"high_level_description\":\"test\"}"),
            ("```json {\"a\":1}```", "{\"a\":1}"),
        ]
        for (i, c) in cases.enumerated() { #expect(OutputSanitiser.stripSingleCodeFence(c.input) == c.expected, "case \(i)") }
    }

    // old: QIS RewriteGuaranteesTests.testDetectFenceOrPreambleTable (the think / fence rows), QMC EnhanceRulesTests (clean: reasoning block)
    @Test func aReasoningTagOrAResidualFenceIsALeak() {
        #expect(OutputSanitiser.leak(in: "<think>reasoning</think>A red mug.") == "output contains <think> reasoning tags")
        #expect(OutputSanitiser.leak(in: "<think>never closed. Warm synthwave") == "output contains <think> reasoning tags")
        #expect(OutputSanitiser.leak(in: "stray </think> close") == "output contains <think> reasoning tags")
        #expect(OutputSanitiser.leak(in: "Some text ```extra fence``` here") == "output contains markdown code fences")
        #expect(OutputSanitiser.leak(in: "A red ceramic mug on a wooden table in warm light.") == nil)
    }

    @Test func anUnterminatedFenceIsNotStrippedSoItIsALeak() {
        let text = OutputSanitiser.stripSingleCodeFence("```\nA mug")
        #expect(text == "```\nA mug")
        #expect(OutputSanitiser.leak(in: text) == "output contains markdown code fences")
    }
}
