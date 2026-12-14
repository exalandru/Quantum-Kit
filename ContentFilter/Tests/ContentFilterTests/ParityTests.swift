import CoreGraphics
import Foundation
import ImageIO
import MLX
import Testing
@testable import QuantumContentFilter

/// Parity of the Swift/MLX port against the PyTorch reference (`scripts/gen-golden.py`; reference = bench.py's float32 CPU run).
/// `Fixtures/golden.json` and `Fixtures/images/*.png` are generated, never edited by hand.
///
/// The weights (172 MB) are not in the repo: the tests look at `$QUANTUM_CF_WEIGHTS` (a file or a folder with `model.safetensors`; for the
/// q8 test `$QUANTUM_CF_WEIGHTS_Q8`), then at the staged store model (`$QUANTUM_DEV_DATA/ContentFilter/{native,q8}`; unset: skip).
/// Without weights the weight-dependent tests are SKIPPED (trait `.enabled(if:)`, shown as skipped, never failed); the preprocessing, rope
/// and sampling tests need none. `QUANTUM_CF_NO_STAGING=1` ignores the staged copy (to exercise the no-weights path).
struct Golden: Decodable {
    struct FP: Decodable { let shape: [Int]; let l2: Double; let mean: Double; let idx: [Int]; let values: [Double] }
    struct U8: Decodable { let sum: Int; let idx: [Int]; let values: [Int] }
    struct Item: Decodable {
        let id: String; let file: String; let bucket: String; let licence: String
        let logits: [Double]; let probs: [Double]; let score: Double; let flagged: Bool
        let intermediates: [String: FP]?; let resized_u8: U8?; let input_tensor: FP?
    }
    struct Rope: Decodable { let sin: FP; let cos: FP }
    let threshold: Double; let images: [Item]; let rope: Rope
}

enum Fx {
    static let golden: Golden = {
        let url = Bundle.module.url(forResource: "golden", withExtension: "json", subdirectory: "Fixtures")!
        return try! JSONDecoder().decode(Golden.self, from: Data(contentsOf: url))
    }()

    static func image(_ it: Golden.Item) -> CGImage {
        let url = Bundle.module.resourceURL!.appendingPathComponent("Fixtures").appendingPathComponent(it.file)
        let src = CGImageSourceCreateWithURL(url as CFURL, nil)!
        return CGImageSourceCreateImageAtIndex(src, 0, nil)!
    }

    static func weights(env: String, store: String) -> URL? {
        var cands: [String] = []
        if let e = ProcessInfo.processInfo.environment[env] { cands.append(e) }
        if ProcessInfo.processInfo.environment["QUANTUM_CF_NO_STAGING"] == nil,
           let dev = ProcessInfo.processInfo.environment["QUANTUM_DEV_DATA"], !dev.isEmpty {
            cands.append("\(dev)/ContentFilter/\(store)/model")
        }
        // A candidate counts only when the weights are really there: the file itself, or a folder holding `model.safetensors`
        // (the staged folder stays behind, empty, once the model is published).
        for c in cands {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: c, isDirectory: &isDir) else { continue }
            if !isDir.boolValue || FileManager.default.fileExists(atPath: c + "/model.safetensors") { return URL(fileURLWithPath: c) }
        }
        return nil
    }

    static let hasNative = weights(env: "QUANTUM_CF_WEIGHTS", store: "native") != nil
    static let hasQ8 = weights(env: "QUANTUM_CF_WEIGHTS_Q8", store: "q8") != nil

    nonisolated(unsafe) static var cache: [String: ContentClassifier] = [:]
    static func classifier(_ env: String, _ store: String) throws -> ContentClassifier {
        if let c = cache[store] { return c }
        Memory.memoryLimit = 8 << 30
        guard let url = weights(env: env, store: store) else {
            throw ContentFilterError.weightsNotFound(store)
        }
        let c = try ContentClassifier.load(from: url)
        cache[store] = c
        return c
    }

    static func relL2(_ a: [Double], _ b: [Double]) -> Double {
        precondition(a.count == b.count)
        var n = 0.0, d = 0.0
        for (x, y) in zip(a, b) { n += (x - y) * (x - y); d += y * y }
        return (n.squareRoot()) / max(d.squareRoot(), 1e-30)
    }

    static func sample(_ a: [Float], _ idx: [Int]) -> [Double] { idx.map { Double(a[$0]) } }
}

@Suite(.serialized) struct ContentFilterParityTests {
    // MARK: no weights needed

    @Test func fixturesAreSmallOrdinaryAndHaveBothDecisions() {
        let g = Fx.golden
        #expect(g.images.count >= 40)
        #expect(g.images.contains { $0.flagged } && g.images.contains { !$0.flagged })
        #expect(g.images.allSatisfy { $0.bucket != "suite_outputs" && !$0.licence.isEmpty })
        for it in g.images {
            let url = Bundle.module.resourceURL!.appendingPathComponent("Fixtures").appendingPathComponent(it.file)
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? Int.max
            #expect(size < 200_000, "\(it.id)")
            #expect(abs(it.score - 0.5) > 1e-3, "\(it.id) sits on the threshold")
        }
    }

    /// The resize is Pillow's integer algorithm: the 8-bit 448×448 image must be identical (sum and 96 sampled bytes exact).
    @Test func preprocessingMatchesPillowExactly() throws {
        var checked = 0
        for it in Fx.golden.images {
            guard let ref = it.resized_u8 else { continue }
            let rgb = try #require(ContentFilterPreprocessing.rgb8(from: Fx.image(it)))
            let r = ContentFilterPreprocessing.resizeBicubic(rgb)
            #expect(r.width == 448 && r.height == 448)
            #expect(r.bytes.map(Int.init).reduce(0, +) == ref.sum, "\(it.id) sum")
            #expect(ref.idx.map { Int(r.bytes[$0]) } == ref.values, "\(it.id) samples")
            let t = ContentFilterPreprocessing.normalized(r)
            let fp = try #require(it.input_tensor)
            // reference tensor is NCHW, ours NHWC: compare norm and mean (layout independent)
            let l2 = t.reduce(0.0) { $0 + Double($1) * Double($1) }.squareRoot()
            #expect(abs(l2 - fp.l2) / fp.l2 < 1e-6, "\(it.id) input l2")
            checked += 1
        }
        #expect(checked == 3)
    }

    @Test func ropeTableMatchesTimm() {
        let (s, c) = ContentClassifier.ropeTables()
        for (arr, fp) in [(s, Fx.golden.rope.sin), (c, Fx.golden.rope.cos)] {
            let got = Fx.sample(arr, fp.idx)
            #expect(Fx.relL2(got, fp.values) < 1e-6)
            let l2 = arr.reduce(0.0) { $0 + Double($1) * Double($1) }.squareRoot()
            #expect(abs(l2 - fp.l2) / fp.l2 < 1e-6)
        }
    }

    @Test func videoSampling() {
        #expect(ContentClassifier.videoSampleIndices(frameCount: 0).isEmpty)
        #expect(ContentClassifier.videoSampleIndices(frameCount: 1) == [0])
        #expect(ContentClassifier.videoSampleIndices(frameCount: 9) == [0, 8])
        #expect(ContentClassifier.videoSampleIndices(frameCount: 10) == [0, 8, 9])
        let s = ContentClassifier.videoSampleIndices(frameCount: 121)
        #expect(s.first == 0 && s.last == 120 && s.count == 16)   // 0, 8, …, 120
        #expect(ContentClassifier.videoSampleIndices(frameCount: 122).suffix(2) == [120, 121])
    }

    @Test func thresholdRule() {
        #expect(ContentClassifier.isFlagged(0.5) && ContentClassifier.isFlagged(0.9))
        #expect(!ContentClassifier.isFlagged(0.4999))
        #expect(ContentClassifier.isFlagged(0.3, threshold: 0.3) && !ContentClassifier.isFlagged(0.3, threshold: 0.7))
    }

    /// A non-finite score reads as flagged (pure function: no weights, no GPU). `NaN >= 0.5` is false, so before the fix it read clean.
    @Test func nonFiniteScoreIsFlagged() {
        #expect(ContentClassifier.isFlagged(.nan))
        #expect(ContentClassifier.isFlagged(.infinity))
        #expect(ContentClassifier.isFlagged(-.infinity))
        #expect(ContentClassifier.isFlagged(.nan, threshold: 1))
        #expect(ContentClassifier.sanitized(.nan) == 1 && ContentClassifier.sanitized(0.25) == 0.25)
    }

    /// `max(best, NaN)` ignores the NaN; the clip aggregation must not.
    @Test func videoAggregationWithANaNFrameIsFlagged() {
        var best: Float = 0
        for frame: Float in [0.1, .nan, 0.2] { best = ContentClassifier.accumulate(best, frameScore: frame) }
        #expect(best == 1)
        #expect(ContentClassifier.isFlagged(best))
        var clean: Float = 0
        for frame: Float in [0.1, 0.3, 0.2] { clean = ContentClassifier.accumulate(clean, frameScore: frame) }
        #expect(clean == 0.3 && !ContentClassifier.isFlagged(clean))
    }

    // MARK: weights needed

    @Test(.enabled(if: Fx.hasNative, "no weights: set QUANTUM_CF_WEIGHTS or stage the native model")) func fp32LogitsProbabilitiesAndDecisions() throws {
        let clf = try Fx.classifier("QUANTUM_CF_WEIGHTS", "native")
        var worstLogit = 0.0, worstProb = 0.0, worstScore = 0.0
        var allP: [Double] = [], allRef: [Double] = []
        for it in Fx.golden.images {
            let l = try clf.logits(image: Fx.image(it)).map(Double.init)
            worstLogit = max(worstLogit, Fx.relL2(l, it.logits))
            let p = ContentClassifier.softmax(l.map(Float.init)).map(Double.init)
            allP += p; allRef += it.probs
            worstProb = max(worstProb, Fx.relL2(p, it.probs))
            let score = Float(p[2] + p[3])
            worstScore = max(worstScore, abs(Double(score) - it.score))
            #expect(ContentClassifier.isFlagged(score) == it.flagged, "decision differs on \(it.id): \(score) vs \(it.score)")
            #expect(clf.score(image: Fx.image(it)) == score)
        }
        print("PARITY fp32 (bf16 weights): worst relL2 logits \(worstLogit), probs \(worstProb), worst |Δscore| \(worstScore), all-probs relL2 \(Fx.relL2(allP, allRef))")
        #expect(Fx.relL2(allP, allRef) <= 1e-4)
        #expect(worstProb <= 1e-4)
        #expect(worstLogit <= 1e-4)
    }

    @Test(.enabled(if: Fx.hasNative, "no weights: set QUANTUM_CF_WEIGHTS or stage the native model")) func intermediateActivations() throws {
        let clf = try Fx.classifier("QUANTUM_CF_WEIGHTS", "native")
        for it in Fx.golden.images {
            guard let ref = it.intermediates else { continue }
            let px = try #require(ContentFilterPreprocessing.pixels(from: Fx.image(it)))
            let got = clf.debugActivations(pixels: px)
            var report: [String] = []
            for (name, fp) in ref.sorted(by: { $0.key < $1.key }) {
                let a = try #require(got[name], "\(name)")
                #expect(a.count == fp.shape.reduce(1, *), "\(name) size")
                let l2 = a.reduce(0.0) { $0 + Double($1) * Double($1) }.squareRoot()
                let eNorm = abs(l2 - fp.l2) / fp.l2
                let eSamples = Fx.relL2(Fx.sample(a, fp.idx), fp.values)
                report.append("\(name) norm \(String(format: "%.1e", eNorm)) samples \(String(format: "%.1e", eSamples))")
                #expect(eNorm <= 1e-4, "\(it.id) \(name) norm"); #expect(eSamples <= 1e-4, "\(it.id) \(name) samples")
            }
            print("ACTIVATIONS \(it.id): " + report.joined(separator: "; "))
        }
    }

    /// q8 (the shipped variant if it holds): decisions identical on every golden image, probabilities close.
    @Test(.enabled(if: Fx.hasQ8, "no q8 weights: set QUANTUM_CF_WEIGHTS_Q8 or stage the q8 model")) func q8DecisionsAndProbabilities() throws {
        let clf = try Fx.classifier("QUANTUM_CF_WEIGHTS_Q8", "q8")
        #expect(clf.isQuantized)
        var all: [Double] = [], ref: [Double] = []
        for it in Fx.golden.images {
            let p = try clf.probabilities(image: Fx.image(it))
            all += p.map(Double.init); ref += it.probs
            #expect(ContentClassifier.isFlagged(ContentClassifier.nsfwScore(p)) == it.flagged, "q8 decision differs on \(it.id)")
        }
        let e = Fx.relL2(all, ref)
        print("PARITY q8: all-probs relL2 \(e)")
        #expect(e <= 3e-2)
    }
}
