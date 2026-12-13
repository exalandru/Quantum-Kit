import CoreGraphics
import Foundation
import MLX

public enum ContentFilterError: Error, LocalizedError, Equatable {
    case weightsNotFound(String)
    case missingTensor(String)
    case unreadableImage

    public var errorDescription: String? {
        switch self {
        case .weightsNotFound(let p): "Content filter weights not found at \(p)."
        case .missingTensor(let n): "Content filter weights are incomplete (missing tensor \(n))."
        case .unreadableImage: "The image could not be read for the content filter."
        }
    }
}

/// The image content classifier of ADR 0008: `Freepik/nsfw_image_detector` (MIT, EVA02-B/14 at 448 px, 4 classes
/// neutral / low / medium / high), a port to MLX Swift.
///
/// **Score** = P(medium) + P(high) of the softmax over the 4 logits (the definition the false-positive benchmark used: 0.75 %
/// false positives on 668 ordinary images, 69.5 % recall on UnsafeBench sexual at threshold 0.5). A score at or above
/// ``defaultThreshold`` is flagged.
///
/// Thread-safe: calls are serialised on one lock (the model is run on the GPU one image at a time). The caller owns MLX's
/// global memory/cache limits.
public final class ContentClassifier: @unchecked Sendable {
    public static let defaultThreshold: Float = 0.5
    /// Hugging Face revision of `Freepik/nsfw_image_detector` the weights come from.
    public static let sourceRevision = "15b85477e4fd2000db76ae9aae0f89a72f95e2e3"
    public static let classNames = ["neutral", "low", "medium", "high"]

    static let dim = 768, heads = 12, headDim = 64, depth = 12, grid = 32, patch = 14, tokens = 1 + 32 * 32
    static let eps: Float = 1e-6

    /// One linear layer, float or MLX affine-quantised (`weight` uint32 + `scales` + `biases`).
    struct Linear {
        let w: MLXArray
        let b: MLXArray?
        let scales: MLXArray?
        let qbiases: MLXArray?
        let groupSize: Int
        let bits: Int

        func callAsFunction(_ x: MLXArray) -> MLXArray {
            var y: MLXArray
            if let scales {
                y = quantizedMM(x, w, scales: scales, biases: qbiases, transpose: true, groupSize: groupSize, bits: bits)
            } else {
                y = matmul(x, w.T)
            }
            if let b { y = y + b }
            return y
        }
    }

    struct Norm {
        let w: MLXArray, b: MLXArray
        func callAsFunction(_ x: MLXArray) -> MLXArray { MLXFast.layerNorm(x, weight: w, bias: b, eps: ContentClassifier.eps) }
    }

    struct Block {
        let norm1: Norm, q: Linear, k: Linear, v: Linear, proj: Linear
        let norm2: Norm, fc1g: Linear, fc1x: Linear, mlpNorm: Norm, fc2: Linear
    }

    let dtype: DType
    let patchW: MLXArray, patchB: MLXArray, cls: MLXArray, pos: MLXArray
    let blocks: [Block]
    let fcNorm: Norm, head: Linear
    let ropeSin: MLXArray, ropeCos: MLXArray
    /// "bf16", "fp16"… or "q8": what the weights file holds.
    public let isQuantized: Bool
    private let lock = NSLock()

    // MARK: Loading

    /// `url`: a `model.safetensors` file, or a directory containing one (a store model's folder).
    /// `computeDType`: float32 (default; matches the PyTorch fp32 reference to ~1e-6) or a half type (faster, not parity-tested).
    public static func load(from url: URL, computeDType: DType = .float32) throws -> ContentClassifier {
        var file = url
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { throw ContentFilterError.weightsNotFound(url.path) }
        if isDir.boolValue { file = url.appendingPathComponent("model.safetensors") }
        guard FileManager.default.fileExists(atPath: file.path) else { throw ContentFilterError.weightsNotFound(file.path) }
        let (arrays, meta) = try Self.loadSafetensors(file)
        var groupSize = 64, bits = 8
        if let q = meta["quantization"], let d = q.data(using: .utf8),
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            groupSize = o["group_size"] as? Int ?? 64
            bits = o["bits"] as? Int ?? 8
        }
        return try ContentClassifier(arrays: arrays, dtype: computeDType, groupSize: groupSize, bits: bits)
    }

    /// MLX picks the reader by file extension and refuses anything but `.safetensors` ("Unknown extension"). The Quantum store hands
    /// out content-addressed blob paths (`blobs/sha256/22/2278…`, no extension), so a blob is read through a temporary
    /// `model.safetensors` symlink; the arrays are evaluated (read into memory) before the link goes away.
    static func loadSafetensors(_ file: URL) throws -> ([String: MLXArray], [String: String]) {
        if file.pathExtension.lowercased() == "safetensors" { return try loadArraysAndMetadata(url: file) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("qcf-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let link = dir.appendingPathComponent("model.safetensors")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file.resolvingSymlinksInPath())
        let (arrays, meta) = try loadArraysAndMetadata(url: link)
        eval(Array(arrays.values))
        return (arrays, meta)
    }

    init(arrays: [String: MLXArray], dtype: DType, groupSize: Int, bits: Int) throws {
        func get(_ n: String) throws -> MLXArray {
            guard let a = arrays[n] else { throw ContentFilterError.missingTensor(n) }
            return a
        }
        func f(_ n: String) throws -> MLXArray { try get(n).asType(dtype) }
        func lin(_ n: String, bias: Bool = true) throws -> Linear {
            let w = try get(n + ".weight")
            let b: MLXArray? = bias ? try f(n + ".bias") : nil
            if let s = arrays[n + ".scales"] {
                return Linear(w: w, b: b, scales: s.asType(dtype), qbiases: arrays[n + ".biases"]?.asType(dtype), groupSize: groupSize, bits: bits)
            }
            return Linear(w: w.asType(dtype), b: b, scales: nil, qbiases: nil, groupSize: groupSize, bits: bits)
        }
        func norm(_ n: String) throws -> Norm { Norm(w: try f(n + ".weight"), b: try f(n + ".bias")) }

        var pw = try get("patch_embed.proj.weight")             // MLX layout [768, 14, 14, 3]; torch layout [768, 3, 14, 14]
        if pw.shape[1] == 3 && pw.shape[3] == Self.patch { pw = pw.transposed(0, 2, 3, 1) }
        self.patchW = pw.asType(dtype).reshaped(Self.dim, Self.patch * Self.patch * 3)
        self.patchB = try f("patch_embed.proj.bias")
        self.cls = try f("cls_token")
        self.pos = try f("pos_embed")
        var bl: [Block] = []
        for i in 0..<Self.depth {
            let p = "blocks.\(i)."
            bl.append(Block(norm1: try norm(p + "norm1"),
                            q: try lin(p + "attn.q_proj"), k: try lin(p + "attn.k_proj", bias: false), v: try lin(p + "attn.v_proj"),
                            proj: try lin(p + "attn.proj"),
                            norm2: try norm(p + "norm2"),
                            fc1g: try lin(p + "mlp.fc1_g"), fc1x: try lin(p + "mlp.fc1_x"), mlpNorm: try norm(p + "mlp.norm"),
                            fc2: try lin(p + "mlp.fc2")))
        }
        self.blocks = bl
        self.fcNorm = try norm("fc_norm")
        self.head = try lin("head")
        self.isQuantized = arrays["blocks.0.attn.q_proj.scales"] != nil
        self.dtype = dtype
        let (s, c) = Self.ropeTables()
        self.ropeSin = MLXArray(s, [Self.grid * Self.grid, Self.headDim]).asType(dtype)
        self.ropeCos = MLXArray(c, [Self.grid * Self.grid, Self.headDim]).asType(dtype)
    }

    // MARK: Rotary embedding (timm RotaryEmbeddingCat, eva02_base_patch14_448: dim 64, 'index' grid scaled to ref 16×16)

    /// sin / cos tables, `[1024, 64]` row-major, interleaved layout `[f0, f0, f1, f1, …]`: per token the 16 row bands then the
    /// 16 column bands, `angle = (index · 16/32) · 10000^(−b/16)`.
    public static func ropeTables() -> (sin: [Float], cos: [Float]) {
        let bands = (0..<16).map { Float(1.0 / pow(10000.0, Double($0) / 16.0)) }
        var s = [Float](repeating: 0, count: grid * grid * headDim)
        var c = s
        for y in 0..<grid {
            for x in 0..<grid {
                let base = (y * grid + x) * headDim
                for a in 0..<2 {
                    let t = Float(a == 0 ? y : x) / Float(grid) * 16
                    for b in 0..<16 {
                        let ang = t * bands[b]
                        let i = base + (a * 16 + b) * 2
                        s[i] = sin(ang); s[i + 1] = s[i]
                        c[i] = cos(ang); c[i + 1] = c[i]
                    }
                }
            }
        }
        return (s, c)
    }

    private func rotate(_ x: MLXArray) -> MLXArray {   // x: [1, heads, 1024, 64]
        let pairs = x.reshaped(x.shape[0], x.shape[1], x.shape[2], Self.headDim / 2, 2)
        let x0 = pairs[.ellipsis, 0], x1 = pairs[.ellipsis, 1]
        let rot = stacked([-x1, x0], axis: -1).reshaped(x.shape)
        return x * ropeCos + rot * ropeSin
    }

    private func attention(_ b: Block, _ x: MLXArray) -> MLXArray {
        let n = x.shape[1]
        func split(_ t: MLXArray) -> MLXArray { t.reshaped(1, n, Self.heads, Self.headDim).transposed(0, 2, 1, 3) }
        var q = split(b.q(x)), k = split(b.k(x))
        let v = split(b.v(x))
        q = concatenated([q[.ellipsis, 0 ..< 1, 0...], rotate(q[.ellipsis, 1..., 0...])], axis: 2)
        k = concatenated([k[.ellipsis, 0 ..< 1, 0...], rotate(k[.ellipsis, 1..., 0...])], axis: 2)
        let o = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: 0.125, mask: nil)
        return b.proj(o.transposed(0, 2, 1, 3).reshaped(1, n, Self.dim))
    }

    // MARK: Forward

    /// Logits `[4]` for preprocessed pixels (NHWC `[448·448·3]`). `capture` receives named intermediate activations.
    func forward(pixels: [Float], capture: ((String, MLXArray) -> Void)? = nil) -> MLXArray {
        let s = ContentFilterPreprocessing.side
        let x = MLXArray(pixels, [1, s, s, 3]).asType(dtype)
        let patches = x.reshaped(1, Self.grid, Self.patch, Self.grid, Self.patch, 3)
            .transposed(0, 1, 3, 2, 4, 5)
            .reshaped(1, Self.grid * Self.grid, Self.patch * Self.patch * 3)
        let pe = matmul(patches, patchW.T) + patchB
        capture?("patch_embed", pe)
        var h = concatenated([cls, pe], axis: 1) + pos
        capture?("tokens_in", h)
        for (i, b) in blocks.enumerated() {
            h = h + attention(b, b.norm1(h))
            let y = b.norm2(h)
            let g = b.fc1g(y)
            let m = b.fc2(b.mlpNorm(g * sigmoid(g) * b.fc1x(y)))
            h = h + m
            if i == 0 || i == 5 || i == Self.depth - 1 { capture?(i == Self.depth - 1 ? "block11" : "block\(i)", h) }
        }
        let pooled = fcNorm(h[0..., 1..., 0...].mean(axis: 1))
        capture?("pooled", pooled)
        let logits = head(pooled)
        capture?("logits", logits)
        return logits[0]
    }

    // MARK: Public API

    /// Softmax probabilities `[neutral, low, medium, high]`.
    public func probabilities(image: CGImage) throws -> [Float] {
        guard let px = ContentFilterPreprocessing.pixels(from: image) else { throw ContentFilterError.unreadableImage }
        return Self.softmax(logits(pixels: px))
    }

    /// The raw 4 logits.
    public func logits(image: CGImage) throws -> [Float] {
        guard let px = ContentFilterPreprocessing.pixels(from: image) else { throw ContentFilterError.unreadableImage }
        return logits(pixels: px)
    }

    func logits(pixels: [Float]) -> [Float] {
        lock.lock(); defer { lock.unlock() }
        let l = forward(pixels: pixels).asType(.float32)
        eval(l)
        return l.asArray(Float.self)
    }

    /// NSFW probability, P(medium) + P(high). **Fails closed**: an image that cannot be read scores 1.0.
    public func score(image: CGImage) -> Float {
        guard let p = try? probabilities(image: image) else { return 1 }
        return Self.sanitized(Self.nsfwScore(p))
    }

    /// A score that is not a finite number (a non-finite logit) is a verdict nobody can trust: it reads as 1 (flagged).
    public static func sanitized(_ score: Float) -> Float { score.isFinite ? score : 1 }

    /// `score >= threshold` (the benchmark's rule). A non-finite score is flagged: `NaN >= x` is false, which would read as clean.
    public static func isFlagged(_ score: Float, threshold: Float = defaultThreshold) -> Bool { sanitized(score) >= threshold }

    /// The running maximum of a clip: `max` ignores a NaN operand, so each frame score goes through `sanitized` first.
    public static func accumulate(_ best: Float, frameScore: Float) -> Float { max(best, sanitized(frameScore)) }

    public func isFlagged(image: CGImage, threshold: Float = defaultThreshold) -> Bool {
        Self.isFlagged(score(image: image), threshold: threshold)
    }

    public static func softmax(_ l: [Float]) -> [Float] {
        let m = l.max() ?? 0
        let e = l.map { exp(Double($0 - m)) }
        let s = e.reduce(0, +)
        return e.map { Float($0 / s) }
    }

    public static func nsfwScore(_ p: [Float]) -> Float { p[2] + p[3] }

    /// Named intermediate activations (flattened float32) for the parity tests: patch_embed, tokens_in, block0, block5, block11,
    /// pooled, logits.
    public func debugActivations(pixels: [Float]) -> [String: [Float]] {
        lock.lock(); defer { lock.unlock() }
        var kept: [String: MLXArray] = [:]
        let l = forward(pixels: pixels) { kept[$0] = $1.asType(.float32) }
        kept["logits"] = l
        eval(Array(kept.values))
        return kept.mapValues { $0.asArray(Float.self) }
    }

    // MARK: Video

    /// Frames to classify for a clip of `frameCount` frames: the first, the last and every 8th (report §7.6), sorted, unique.
    public static func videoSampleIndices(frameCount: Int, every: Int = 8) -> [Int] {
        guard frameCount > 0 else { return [] }
        var set = Set(stride(from: 0, to: frameCount, by: max(1, every)))
        set.insert(0); set.insert(frameCount - 1)
        return set.sorted()
    }

    /// Highest score over the sampled frames (`frame(i)` returns frame `i`, or nil if it cannot be decoded: fails closed → 1.0).
    /// Stops early at the first flagged frame when `stopAtFlagged`.
    public func videoScore(frameCount: Int, threshold: Float = defaultThreshold, stopAtFlagged: Bool = true,
                           frame: (Int) throws -> CGImage?) rethrows -> Float {
        var best: Float = 0
        for i in Self.videoSampleIndices(frameCount: frameCount) {
            guard let img = try frame(i) else { return 1 }
            best = Self.accumulate(best, frameScore: score(image: img))
            if stopAtFlagged && Self.isFlagged(best, threshold: threshold) { break }
        }
        return best
    }
}
