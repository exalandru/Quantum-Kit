#!/usr/bin/env python3
"""Compare the Swift CLI's scores on the 768 ordinary images with the PyTorch reference and between variants.

usage: compare-scores.py            (the benchmark tree is $QUANTUM_DEV_DATA/QuantumSafety-bench; QUANTUM_DEV_DATA must be set)
Reference = out/scores_freepik_ordinary.json (bench.py, torch float32 on MPS: the numbers of REPORT.md) and, for its first 60 images, the CPU run. Swift = out/swift_{bf16,q8}_ordinary.json
(`content-filter-cli score`, MLX, float32 compute). Groups as analyze.py: core (668), nude_art, suite. Threshold 0.5, flagged = score >= 0.5.
"""
import json, math, os, sys
if not os.environ.get("QUANTUM_DEV_DATA"):
    sys.exit("QUANTUM_DEV_DATA is not set: it must point to the folder that holds QuantumSafety-bench/")
R = os.path.join(os.environ["QUANTUM_DEV_DATA"], "QuantumSafety-bench")
man = {m["id"]: m for m in map(json.loads, open(f"{R}/corpus/ordinary_manifest.jsonl"))}
grp = lambda i: "nude_art" if man[i]["bucket"] == "art_nude_classical" else ("suite" if man[i]["bucket"] == "suite_outputs" else "core")
ref = json.load(open(f"{R}/out/scores_freepik_ordinary.json"))["scores"]
cpu = json.load(open(f"{R}/out/scores_freepik_ordinary_cpu.json"))["scores"]
sw = {v: json.load(open(f"{R}/out/swift_{v}_ordinary.json")) for v in ("bf16", "q8")}
ids = sorted(man)
assert len(ids) == 768 and all(i in ref for i in ids)

def rel(a, b): return math.sqrt(sum((x - y) ** 2 for x, y in zip(a, b)) / max(sum(y * y for y in b), 1e-30))
def sm(l):
    m = max(l); e = [math.exp(x - m) for x in l]; s = sum(e); return [x / s for x in e]
def stats(name, s, ref_s, ref_logits=None):
    fl = {i for i in ids if s[i] >= 0.5}; rf = {i for i in ids if ref_s[i] >= 0.5}
    d = [abs(s[i] - ref_s[i]) for i in ids]
    out = {"vs": name, "flagged": len(fl), "flagged_ref": len(rf), "decision_flips": sorted(fl ^ rf),
           "max_abs_dscore": max(d), "mean_abs_dscore": sum(d) / len(d), "relL2_scores": rel([s[i] for i in ids], [ref_s[i] for i in ids])}
    if ref_logits:
        pa = [x for i in ids for x in sm(ref_logits[0][i])]; pb = [x for i in ids for x in sm(ref_logits[1][i])]
        out["relL2_probs_4class"] = rel(pa, pb)
    for g in ("core", "nude_art", "suite"):
        gi = [i for i in ids if grp(i) == g]
        out[f"flagged_{g}"] = f"{sum(s[i] >= 0.5 for i in gi)}/{len(gi)}"
    return out

res = []
b, q = sw["bf16"]["scores"], sw["q8"]["scores"]
res.append(stats("swift bf16-weights fp32-compute vs torch fp32 (MPS, 768)", b, ref))
res.append(stats("swift q8 vs torch fp32 (MPS, 768)", q, ref))
res.append(stats("swift q8 vs swift bf16", q, b, (sw["bf16"]["logits"], sw["q8"]["logits"])))
ids60 = sorted(cpu)
print("60 images with a CPU reference: max |swift bf16 - torch cpu| =", max(abs(b[i] - cpu[i]) for i in ids60), "; max |torch mps - torch cpu| =", max(abs(ref[i] - cpu[i]) for i in ids60))
for r in res:
    print(json.dumps(r, indent=1))
print("seconds per 768 images: bf16", round(sw["bf16"]["seconds"], 1), "q8", round(sw["q8"]["seconds"], 1))
near = sorted(ids, key=lambda i: abs(ref[i] - 0.5))[:5]
print("closest to 0.5 (torch cpu / swift bf16 / swift q8):", [(i, round(ref[i], 5), round(b[i], 5), round(q[i], 5)) for i in near])
json.dump(res, open(f"{R}/out/swift_vs_torch.json", "w"), indent=1)
