#!/usr/bin/env python3
"""Freepik/nsfw_image_detector (timm EVA02-B/14-448 head, MIT) -> suite store files, MLX layout.

usage: convert-weights.py <src model.safetensors> <out dir>     (system python3 with `mlx`; no torch needed)
writes <out>/bf16/model.safetensors and <out>/q8/model.safetensors:
  - tensor names unchanged (timm names); patch_embed.proj.weight [768,3,14,14] -> MLX layout [768,14,14,3]
  - bf16: values byte-identical to the source otherwise (the source is bf16), metadata {"format": "mlx"}
  - q8: the 84 attention / MLP linear weights (q_proj k_proj v_proj proj fc1_g fc1_x fc2 of the 12 blocks) become MLX affine
    8-bit, group size 64 (`<name>.weight` uint32 + `<name>.scales` + `<name>.biases`, scales/biases bf16); everything else
    (patch conv, cls, pos_embed, norms, biases, head) stays bf16. metadata {"format": "mlx", "quantization": ...}
Tensors sorted by key. Deterministic.
"""
import hashlib, json, os, sys
import mlx.core as mx

src, out = sys.argv[1], sys.argv[2]
W = mx.load(src)
assert len(W) == 236, len(W)
QUANT = ("attn.q_proj.weight", "attn.k_proj.weight", "attn.v_proj.weight", "attn.proj.weight",
         "mlp.fc1_g.weight", "mlp.fc1_x.weight", "mlp.fc2.weight")

def base():
    d = {}
    for k in sorted(W):
        v = W[k]
        assert v.dtype == mx.bfloat16, (k, v.dtype)
        if k == "patch_embed.proj.weight":
            v = v.transpose(0, 2, 3, 1)
        d[k] = mx.contiguous(v)
    return d

def write(d, sub, meta):
    os.makedirs(f"{out}/{sub}", exist_ok=True)
    p = f"{out}/{sub}/model.safetensors"
    mx.save_safetensors(p, d, metadata=meta)
    h = hashlib.sha256(open(p, "rb").read()).hexdigest()
    print(f"{p}: {len(d)} tensors, {os.path.getsize(p)} bytes, sha256 {h}")

b = base()
write(b, "bf16", {"format": "mlx"})
q = {}
n = 0
for k, v in b.items():
    if k.startswith("blocks.") and k.endswith(QUANT):
        wq, s, bi = mx.quantize(v, group_size=64, bits=8)
        stem = k[: -len(".weight")]
        q[k], q[stem + ".scales"], q[stem + ".biases"] = wq, s, bi
        n += 1
    else:
        q[k] = v
assert n == 84, n
q = {k: q[k] for k in sorted(q)}
write(q, "q8", {"format": "mlx", "quantization": json.dumps({"mode": "affine", "bits": 8, "group_size": 64})})
