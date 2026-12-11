import Foundation
import Testing
@testable import QuantumRewriting

/// The format a rewriter serves, selected by the `stylus.json` marker; the verbatim Stylus system prompt and `Target:` turn; the accepted ids.
struct PromptFormatTests {
    private func scratch() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("qrw-format-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    // old: QMC StylusFormatTests.testAMarkerWithPromptFormat1SelectsStylus, QIS StylusFormatTests.testPromptFormatIsDetectedFromTheMarker (1)
    @Test func aMarkerWithPromptFormat1SelectsStylus() throws {
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("stylus.json")
        try Data(#"{"model":"stylus-4b","version":"1.5","promptFormat":1}"#.utf8).write(to: url)
        #expect(try PromptFormat.detect(markerURL: url) == .stylus)
        #expect(try StylusMarker.load(from: url) == StylusMarker(model: "stylus-4b", version: "1.5", promptFormat: 1))
    }

    // old: QMC testNoMarkerIsTheGenericFormat, QIS testPromptFormatIsDetectedFromTheMarker (no marker)
    @Test func noMarkerIsTheGenericFormat() throws {
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try PromptFormat.detect(markerURL: nil) == .generic)
        #expect(try PromptFormat.detect(markerURL: dir.appendingPathComponent("stylus.json")) == .generic)
    }

    // old: QMC testAnUnknownPromptFormatIsAnError, QIS testPromptFormatIsDetectedFromTheMarker (promptFormat 2)
    @Test func anUnknownPromptFormatIsAnError() throws {
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("stylus.json")
        try Data(#"{"model":"stylus-4b","version":"2.0","promptFormat":2}"#.utf8).write(to: url)
        #expect(throws: StylusMarkerError.unknownPromptFormat(2)) { try PromptFormat.detect(markerURL: url) }
        #expect(StylusMarkerError.unknownPromptFormat(2).errorDescription == "'stylus.json' names promptFormat 2; this engine serves promptFormat 1")
    }

    // old: QMC testAMalformedMarkerIsAnError, QIS testPromptFormatIsDetectedFromTheMarker (no promptFormat)
    @Test func aMalformedMarkerIsAnError() throws {
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("stylus.json")
        try Data(#"{"model":"stylus-4b"}"#.utf8).write(to: url)
        #expect(throws: StylusMarkerError.invalid) { try PromptFormat.detect(markerURL: url) }
        try Data(#"{"model":"","promptFormat":1}"#.utf8).write(to: url)
        #expect(throws: StylusMarkerError.invalid) { try PromptFormat.detect(markerURL: url) }
        try Data("not json".utf8).write(to: url)
        #expect(throws: StylusMarkerError.invalid) { try PromptFormat.detect(markerURL: url) }
        #expect(StylusMarkerError.invalid.errorDescription == "'stylus.json' is not a valid marker (expected {\"model\": …, \"version\": …, \"promptFormat\": …})")
    }

    @Test func aMarkerWithoutAVersionLoadsWithAnEmptyOne() throws {
        let m = try StylusMarker.parse(data: Data(#"{"model":"stylus-4b","promptFormat":1}"#.utf8))
        #expect(m == StylusMarker(model: "stylus-4b", version: "", promptFormat: 1))
    }

    // old: QMC testTheRewriteAcceptsTheStoreIdAndTheCustomFolderIdOnly (logicalPath)
    @Test func theMarkerLivesAtModelStylusJson() {
        #expect(StylusMarker.fileName == "stylus.json")
        #expect(StylusMarker.logicalPath == "model/stylus.json")
        #expect(StylusMarker.supportedPromptFormat == 1)
    }

    // old: QMC testTheSystemPromptIsTheHFUsageTextVerbatim (QIS carried the same text without a test)
    @Test func theSystemPromptIsTheHFUsageTextVerbatim() {
        #expect(StylusFormat.systemPrompt == "You are Stylus, a prompt rewriter for generative models. The first line names the target model and its options; rewrite the request that follows into the prompt that model expects. Output only that prompt.")
    }

    @Test func stylusOwnRefusalLineIsRecognisedAndIsNotAPrompt() {
        #expect(StylusFormat.isRefusal("Refused: Stylus does not write nude or sexual depictions of minors."))
        #expect(StylusFormat.isRefusal("\n Refused: anything"))
        #expect(!StylusFormat.isRefusal("A red mug. Refused entry sign in the background."))
        #expect(!StylusFormat.isRefusal(""))
        #expect(StylusFormat.refusalNote == "Stylus doesn't write nude or sexual depictions of minors, so this request was not rewritten.")
    }

    // old: QIS testStylusMessagesAreTheSystemPromptAndTheTargetTurn / testLTXTurn..., QMC testASungFamilyGetsTheTargetLineAndTheIdea / testAnInstrumentalFamilyNamesTheOption
    @Test func theUserTurnIsTheTargetLineABlankLineAndTheIdea() {
        #expect(StylusFormat.userTurn(target: "flux-3-klein", idea: "idea") == "Target: flux-3-klein\n\nidea")
        #expect(StylusFormat.userTurn(target: "ltx", options: ["5 s"], idea: "a fox") == "Target: ltx, 5 s\n\na fox")
        #expect(StylusFormat.userTurn(target: "heartmula", options: ["instrumental"], idea: "x") == "Target: heartmula, instrumental\n\nx")
        #expect(StylusFormat.userTurn(target: "minimax-music-3", options: ["sung", "92 bpm", "A minor"], idea: "x")
            == "Target: minimax-music-3, sung, 92 bpm, A minor\n\nx")
    }

    // old: QIS testRewriterSlotAcceptsTheStoreAndTheCustomFolderIds, QMC testTheRewriteAcceptsTheStoreIdAndTheCustomFolderIdOnly, QMC testTheServerAcceptsTheCustomRewriterJobAndNoOtherId
    @Test func everyAppAcceptsStylusAndTheCustomFolder() {
        #expect(RewriterModelIds.accepted == ["stylus-4b", "custom-rewriter"])
        #expect(RewriterModelIds.custom == "custom-rewriter")
        #expect(RewriterModelIds.stylus == "stylus-4b")
        #expect(!RewriterModelIds.accepted.contains("gemma-4-e4b-it"))
        #expect(!RewriterModelIds.accepted.contains("krea-2-turbo"))
    }
}
