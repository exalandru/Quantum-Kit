import CoreGraphics
import Foundation

/// The reference preprocessing of `Freepik/nsfw_image_detector`, bit for bit:
/// `timm.create_transform(Resize((448, 448), BICUBIC) [crop_mode squash, crop_pct 1] → ToTensor → Normalize(CLIP mean/std))`
/// applied to a PIL RGB image. PIL's `Image.resize` for 8-bit RGB is a separable, antialiased (support scaled by the
/// reduction factor) bicubic (a = −0.5) convolution in 22-bit fixed point, horizontal pass first, each pass rounded and
/// clipped to 8 bits. This file re-implements that algorithm (Pillow `Resample.c`), so the same pixels give the same
/// 8-bit 448×448 image; the float normalisation is `(u8 / 255 − mean) / std` in float32 like torch.
public enum ContentFilterPreprocessing {
    public static let side = 448
    public static let mean: [Float] = [0.48145466, 0.4578275, 0.40821073]
    public static let std: [Float] = [0.26862954, 0.26130258, 0.27577711]

    /// Decoded 8-bit RGB pixels (row-major, 3 bytes per pixel). Colour values are the image's own (no colour management), as PIL does.
    public struct RGB8: Sendable {
        public var width: Int
        public var height: Int
        public var bytes: [UInt8]
        public init(width: Int, height: Int, bytes: [UInt8]) {
            precondition(bytes.count == width * height * 3)
            self.width = width; self.height = height; self.bytes = bytes
        }
    }

    // MARK: CGImage → RGB8

    /// Raw RGB bytes of a CGImage. Alpha is dropped (un-premultiplied first), like PIL's `convert("RGB")`; a grey image is
    /// replicated to three channels. The context uses the image's own RGB/grey colour space so CoreGraphics does not convert values.
    public static func rgb8(from image: CGImage) -> RGB8? {
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return nil }
        let src = image.colorSpace
        if let src, src.model == .monochrome {
            var grey = [UInt8](repeating: 0, count: w * h)
            let ok = grey.withUnsafeMutableBytes { buf -> Bool in
                guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                          space: src, bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
                ctx.interpolationQuality = .none
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            guard ok else { return nil }
            var out = [UInt8](repeating: 0, count: w * h * 3)
            for i in 0..<(w * h) { out[3 * i] = grey[i]; out[3 * i + 1] = grey[i]; out[3 * i + 2] = grey[i] }
            return RGB8(width: w, height: h, bytes: out)
        }
        let space: CGColorSpace
        if let src, src.model == .rgb { space = src } else { space = CGColorSpace(name: CGColorSpace.sRGB)! }
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let ok = rgba.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        var out = [UInt8](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            let a = Int(rgba[4 * i + 3])
            for c in 0..<3 {
                let v = Int(rgba[4 * i + c])
                out[3 * i + c] = (a == 255 || a == 0) ? UInt8(v) : UInt8(min(255, (v * 255 + a / 2) / a))
            }
        }
        return RGB8(width: w, height: h, bytes: out)
    }

    // MARK: Pillow bicubic resize (8 bit, 3 channels)

    private static let precisionBits = 32 - 8 - 2

    private static func bicubic(_ xIn: Double) -> Double {
        let a = -0.5
        let x = abs(xIn)
        if x < 1 { return ((a + 2) * x - (a + 3)) * x * x + 1 }
        if x < 2 { return (((x - 5) * x + 8) * x - 4) * a }
        return 0
    }

    /// Pillow `precompute_coeffs` + `normalize_coeffs_8bpc` for the full box (0, inSize).
    private static func coefficients(inSize: Int, outSize: Int) -> (ksize: Int, bounds: [(min: Int, count: Int)], k: [Int]) {
        let scale = Double(inSize) / Double(outSize)
        let filterScale = max(scale, 1.0)
        let support = 2.0 * filterScale
        let ksize = Int(support.rounded(.up)) * 2 + 1
        let ss = 1.0 / filterScale
        var bounds = [(min: Int, count: Int)](repeating: (0, 0), count: outSize)
        var kk = [Int](repeating: 0, count: outSize * ksize)
        let one = Double(1 << precisionBits)
        for xx in 0..<outSize {
            let center = (Double(xx) + 0.5) * scale
            var xmin = Int(center - support + 0.5)
            if xmin < 0 { xmin = 0 }
            var xmax = Int(center + support + 0.5)
            if xmax > inSize { xmax = inSize }
            xmax -= xmin
            var w = [Double](repeating: 0, count: ksize)
            var total = 0.0
            for x in 0..<xmax {
                let v = bicubic((Double(x + xmin) - center + 0.5) * ss)
                w[x] = v; total += v
            }
            for x in 0..<xmax {
                if total != 0 { w[x] /= total }
                let f = w[x] * one
                kk[xx * ksize + x] = Int(f < 0 ? f - 0.5 : f + 0.5)   // C cast truncates toward zero
            }
            bounds[xx] = (xmin, xmax)
        }
        return (ksize, bounds, kk)
    }

    private static func clip8(_ v: Int) -> UInt8 { v < 0 ? 0 : (v > 255 ? 255 : UInt8(v)) }

    /// `PIL.Image.resize((outW, outH), Image.BICUBIC)` on an RGB image (horizontal pass, then vertical pass).
    public static func resizeBicubic(_ src: RGB8, to outW: Int = side, _ outH: Int = side) -> RGB8 {
        var cur = src
        if cur.width != outW {
            let (ksize, bounds, k) = coefficients(inSize: cur.width, outSize: outW)
            var out = [UInt8](repeating: 0, count: outW * cur.height * 3)
            let inW = cur.width, h = cur.height
            cur.bytes.withUnsafeBufferPointer { sp in
                out.withUnsafeMutableBufferPointer { dp in
                    k.withUnsafeBufferPointer { kp in
                        for y in 0..<h {
                            for xx in 0..<outW {
                                let (xmin, n) = bounds[xx]
                                var s0 = 1 << (precisionBits - 1), s1 = s0, s2 = s0
                                let kb = xx * ksize
                                for x in 0..<n {
                                    let kv = kp[kb + x]
                                    let p = (y * inW + xmin + x) * 3
                                    s0 += Int(sp[p]) * kv; s1 += Int(sp[p + 1]) * kv; s2 += Int(sp[p + 2]) * kv
                                }
                                let o = (y * outW + xx) * 3
                                dp[o] = clip8(s0 >> precisionBits); dp[o + 1] = clip8(s1 >> precisionBits); dp[o + 2] = clip8(s2 >> precisionBits)
                            }
                        }
                    }
                }
            }
            cur = RGB8(width: outW, height: h, bytes: out)
        }
        if cur.height != outH {
            let (ksize, bounds, k) = coefficients(inSize: cur.height, outSize: outH)
            var out = [UInt8](repeating: 0, count: cur.width * outH * 3)
            let w = cur.width
            cur.bytes.withUnsafeBufferPointer { sp in
                out.withUnsafeMutableBufferPointer { dp in
                    k.withUnsafeBufferPointer { kp in
                        for yy in 0..<outH {
                            let (ymin, n) = bounds[yy]
                            let kb = yy * ksize
                            for x in 0..<w {
                                var s0 = 1 << (precisionBits - 1), s1 = s0, s2 = s0
                                for y in 0..<n {
                                    let kv = kp[kb + y]
                                    let p = ((ymin + y) * w + x) * 3
                                    s0 += Int(sp[p]) * kv; s1 += Int(sp[p + 1]) * kv; s2 += Int(sp[p + 2]) * kv
                                }
                                let o = (yy * w + x) * 3
                                dp[o] = clip8(s0 >> precisionBits); dp[o + 1] = clip8(s1 >> precisionBits); dp[o + 2] = clip8(s2 >> precisionBits)
                            }
                        }
                    }
                }
            }
            cur = RGB8(width: w, height: outH, bytes: out)
        }
        return cur
    }

    /// Normalised float32 input, NHWC `[side, side, 3]` flattened (the model's layout; the reference tensor is NCHW).
    public static func normalized(_ img: RGB8) -> [Float] {
        precondition(img.width == side && img.height == side)
        var out = [Float](repeating: 0, count: side * side * 3)
        for i in 0..<(side * side) {
            for c in 0..<3 {
                let x = Float(img.bytes[3 * i + c]) / 255
                out[3 * i + c] = (x - mean[c]) / std[c]
            }
        }
        return out
    }

    /// Full pipeline: CGImage → 448×448 normalised floats (NHWC, flattened).
    public static func pixels(from image: CGImage) -> [Float]? {
        guard let rgb = rgb8(from: image) else { return nil }
        return normalized(resizeBicubic(rgb))
    }
}
