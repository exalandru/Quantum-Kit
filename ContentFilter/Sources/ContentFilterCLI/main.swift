import Foundation
import ImageIO
import MLX
import QuantumContentFilter

// content-filter-cli score <weights dir|file> <manifest.jsonl> <out.json> [--limit N] [--dtype float32|float16|bfloat16]
// Scores every manifest row {"id", "file"} with the MLX classifier. Writes {"scores": {id: score}, "logits": {id: [4]}, ...}.
// MLX memory is capped at 8 GB.

func fail(_ s: String) -> Never { FileHandle.standardError.write(Data((s + "\n").utf8)); exit(2) }

let args = Array(CommandLine.arguments.dropFirst())
// content-filter-cli rgb <image> <out.raw>: the decoded 8-bit RGB (w, h as text on stdout, then raw bytes in the file), for decoder comparisons with PIL.
if args.count == 3, args[0] == "rgb" {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: args[1]) as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil), let rgb = ContentFilterPreprocessing.rgb8(from: img) else { fail("cannot decode") }
    try Data(rgb.bytes).write(to: URL(fileURLWithPath: args[2]))
    print(rgb.width, rgb.height)
    exit(0)
}
guard args.count >= 4, args[0] == "score" else {
    fail("usage: content-filter-cli score <weights dir|file> <manifest.jsonl> <out.json> [--limit N] [--dtype float32|float16|bfloat16]")
}
var limit = Int.max
var dtype: DType = .float32
var i = 4
while i < args.count {
    switch args[i] {
    case "--limit": limit = Int(args[i + 1]) ?? Int.max; i += 2
    case "--dtype":
        dtype = ["float16": DType.float16, "bfloat16": .bfloat16][args[i + 1]] ?? .float32; i += 2
    default: fail("unknown argument \(args[i])")
    }
}
Memory.memoryLimit = 8 << 30
Memory.cacheLimit = 1 << 30

let rows = try String(contentsOfFile: args[2], encoding: .utf8).split(separator: "\n").compactMap { line -> (String, String)? in
    guard let o = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
          let id = o["id"] as? String, let file = o["file"] as? String else { return nil }
    return (id, file)
}.prefix(limit)

let classifier = try ContentClassifier.load(from: URL(fileURLWithPath: args[1]), computeDType: dtype)
var scores: [String: Double] = [:], logits: [String: [Double]] = [:]
let t0 = Date()
for (n, (id, file)) in rows.enumerated() {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: file) as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { fail("cannot decode \(file)") }
    let l = try classifier.logits(image: img)
    let p = ContentClassifier.softmax(l)
    scores[id] = Double(p[2] + p[3])
    logits[id] = l.map(Double.init)
    if n % 100 == 0 { print("\(n)/\(rows.count) \(String(format: "%.1f", Date().timeIntervalSince(t0))) s"); fflush(stdout) }
}
let out: [String: Any] = ["weights": args[1], "dtype": "\(dtype)", "quantized": classifier.isQuantized, "n": scores.count,
                          "seconds": Date().timeIntervalSince(t0), "scores": scores, "logits": logits]
try JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]).write(to: URL(fileURLWithPath: args[3]))
print("done \(scores.count) images in \(String(format: "%.1f", Date().timeIntervalSince(t0))) s")
