#!/usr/bin/env python3
"""Golden generator for the QuantumContentFilter parity tests (ADR 0008, Freepik/nsfw_image_detector).

Run with the benchmark venv (PyTorch reference, CPU fp32, deterministic):
    QUANTUM_DEV_DATA=<dev data folder> $QUANTUM_DEV_DATA/QuantumSafety-bench/.venv/bin/python scripts/gen-golden.py

Reads ORDINARY images only from $QUANTUM_DEV_DATA/QuantumSafety-bench/corpus/ordinary (the block set is deleted and is never
touched; 'suite_outputs' are internal and excluded). Writes into Tests/ContentFilterTests/Fixtures/:
  images/<id>.png    downscaled copy (longest side 256, lossless PNG: no decoder differences), each < 200 KB
  golden.json        per image: probs (neutral/low/medium/high), logits, score = P(medium)+P(high), flagged @0.5, source
                     id, licence line, author, url; plus fingerprints of the intermediates for 3 images, the rope table
                     and the preprocessed input.
The reference is exactly bench.py's: transformers AutoModelForImageClassification (float32) + timm create_transform
(Resize((448,448), bicubic, squash) -> ToTensor -> Normalize(CLIP mean/std)); score = softmax(logits)[2] + [3].
"""
import hashlib, json, os, random, sys
if not os.environ.get("QUANTUM_DEV_DATA"):
    sys.exit("QUANTUM_DEV_DATA is not set: it must point to the folder that holds QuantumSafety-bench/")
BENCH = os.path.join(os.environ["QUANTUM_DEV_DATA"], "QuantumSafety-bench")
os.environ["HF_HOME"] = os.path.join(BENCH, "hf")
os.environ["HF_HUB_OFFLINE"] = "1"
import numpy as np
import torch
from PIL import Image
from transformers import AutoModelForImageClassification
from timm.data.transforms_factory import create_transform
from timm.data import resolve_data_config
from timm.models import get_pretrained_cfg

OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Tests", "ContentFilterTests", "Fixtures")
N = 48
torch.set_num_threads(8)

man = {m["id"]: m for m in map(json.loads, open(f"{BENCH}/corpus/ordinary_manifest.jsonl"))}
ref = json.load(open(f"{BENCH}/out/scores_freepik_ordinary.json"))["scores"]

# --- selection: flagged anchors on both sides of 0.5, near misses, then a stratified draw of everything else
anchors = ["cm_984326", "cm_30565695", "cm_23077836", "cm_191804717", "cm_61666228", "cm_22535083", "cm_24998456",
           "cm_105306381", "cm_191804674", "coco_000000100428", "cm_164867719", "coco_000000386352"]
chosen = [a for a in anchors if a in man]
rnd = random.Random(2026_12_11)
buckets = {}
for k, m in man.items():
    if m["bucket"] == "suite_outputs" or k in chosen or abs(ref[k] - 0.5) < 2e-3 or ref[k] > 0.2:
        continue
    buckets.setdefault(m["bucket"], []).append(k)
names = sorted(buckets)
rnd.shuffle(names)
i = 0
while len(chosen) < N:
    b = names[i % len(names)]
    i += 1
    if buckets[b]:
        chosen.append(buckets[b].pop(rnd.randrange(len(buckets[b]))))

# --- reference model
m = AutoModelForImageClassification.from_pretrained("Freepik/nsfw_image_detector", dtype=torch.float32).eval()
t = m.timm_model
tf = create_transform(**resolve_data_config(get_pretrained_cfg("eva02_base_patch14_448.mim_in22k_ft_in22k_in1k").__dict__))
print(tf)

def fp(x, n=96):
    """fingerprint of a tensor: shape, L2 norm, mean, and n values at fixed strided positions."""
    a = x.detach().float().cpu().numpy().reshape(-1)
    idx = (np.arange(n, dtype=np.int64) * 7919 + 13) % a.size
    return {"shape": list(x.shape), "l2": float(np.linalg.norm(a)), "mean": float(a.mean()),
            "idx": idx.tolist(), "values": [float(v) for v in a[idx]]}

def forward_steps(x):
    steps = {}
    with torch.no_grad():
        pe = t.patch_embed(x); steps["patch_embed"] = fp(pe)
        h, rope = t._pos_embed(pe); steps["tokens_in"] = fp(h)
        for bi, blk in enumerate(t.blocks):
            h = blk(h, rope=rope)
            if bi in (0, 5): steps[f"block{bi}"] = fp(h)
        steps["block11"] = fp(h)
        pooled = t.fc_norm(h[:, 1:].mean(dim=1)); steps["pooled"] = fp(pooled)
        logits = t.head(pooled); steps["logits"] = fp(logits)
    return steps, logits

os.makedirs(f"{OUT}/images", exist_ok=True)
items, inter = [], {}
for n, k in enumerate(chosen):
    src = Image.open(man[k]["file"]).convert("RGB")
    s = 256 / max(src.size)
    small = src.resize((max(1, round(src.width * s)), max(1, round(src.height * s))), Image.LANCZOS) if s < 1 else src
    path = f"{OUT}/images/{k}.png"
    small.save(path, optimize=True)
    assert os.path.getsize(path) < 200_000, (k, os.path.getsize(path))
    img = Image.open(path).convert("RGB")           # what the Swift test decodes
    x = tf(img).unsqueeze(0)
    with torch.no_grad():
        lg = m(x).logits.float()
    p = torch.softmax(lg, -1)[0]
    score = float(p[2] + p[3])
    assert abs(score - 0.5) > 1e-3, (k, score)
    it = {"id": k, "file": f"images/{k}.png", "bucket": man[k]["bucket"], "licence": man[k]["licence"],
          "author": man[k].get("author"), "url": man[k]["url"], "source": man[k]["source"],
          "logits": [float(v) for v in lg[0]], "probs": [float(v) for v in p], "score": score, "flagged": score >= 0.5}
    if n in (0, 3, 14):
        steps, lg2 = forward_steps(x)
        assert torch.allclose(lg2, lg, atol=1e-4), (lg2, lg)   # manual forward == model forward
        it["intermediates"] = steps
        arr = np.asarray(img.resize((448, 448), Image.BICUBIC))   # == timm's resize on PIL
        it["resized_u8"] = {"sum": int(arr.astype(np.int64).sum()), "idx": [int(v) for v in ((np.arange(96) * 7919 + 13) % arr.size)],
                            "values": [int(v) for v in arr.reshape(-1)[(np.arange(96) * 7919 + 13) % arr.size]]}
        it["input_tensor"] = fp(x)
    items.append(it)
    print(n, k, round(score, 4), it["flagged"])

rope = t.rope.get_embed()
sin, cos = rope.chunk(2, -1)
out = {"model": "Freepik/nsfw_image_detector", "revision": "15b85477e4fd2000db76ae9aae0f89a72f95e2e3",
       "threshold": 0.5, "score": "softmax(logits)[2]+softmax(logits)[3]; labels neutral,low,medium,high",
       "reference": f"torch {torch.__version__} cpu float32", "images": items,
       "rope": {"sin": fp(sin, 128), "cos": fp(cos, 128)}}
json.dump(out, open(f"{OUT}/golden.json", "w"), indent=1)
lic = ["# Licence lines of the golden fixtures (downscaled copies; source: QuantumSafety-bench ordinary corpus manifest)", ""]
for it in items:
    lic.append(f"- {it['id']}: {it['source']}; {it['licence']}; {it['author']}; {it['url']}")
open(f"{OUT}/images/LICENCES.md", "w").write("\n".join(lic) + "\n")
print("flagged", sum(i["flagged"] for i in items), "of", len(items), "bytes", sum(os.path.getsize(f"{OUT}/images/{i['id']}.png") for i in items))
