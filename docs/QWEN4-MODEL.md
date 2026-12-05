# Qwen4-35B-A3B model notes (research input for this image)

Everything below was researched from the upstream repos and model cards on 2026-12-05. It explains
**what the model actually is**, **how the GGUF shards are laid out**, and **which pack to mount** —
so a user or an agent can make the right `GGUF_DIR` / env choices without re-doing the research.

Sources:
- https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF (official quants + the `engram/` folder)
- https://huggingface.co/SC117/Qwen4-35B-A3B-abliterated-UD-GGUF (abliterated UD tiers)
- https://huggingface.co/OpenUncensored/Qwen4-35B-A3B-Uncensored-GGUF
- https://huggingface.co/AtomicChat/Qwen4-35B-A3B-Uncensored-GGUF
- https://huggingface.co/bartowski/OpenUncensored_Qwen4-35B-A3B-Uncensored-GGUF

## 1. What the model is

Qwen4-35B-A3B is **not** a plain 35B dense model. It is three parts:

| Part | Size | What it does |
|---|---|---|
| MoE trunk | 35B total, **3B active per token** | the actual transformer; only ~3B parameters fire per token |
| **Engram** (PLE table) | **20.5B values** | a per-layer n-gram embedding table (bigram/trigram lookup injected at layer 2). Tensor: `per_layer_token_embd.weight`, 128 × 160,003,584 |
| MTP | small | multi-token-prediction draft head (used when `MTP=on`) |

Because the engram table is looked up (not multiplied through experts), it costs **disk/RAM, not
speed**. The trunk's expert reads are what cost tokens/second. This is the key to the whole quant
decision below.

## 2. The GGUF shard layout (why every pack is exactly 2 files)

Every quant in these repos ships as two files:

- **`...-00001-of-00002.gguf`** — trunk + MTP weights. *This* is the part that affects decode speed
  (every expert read per token streams these bytes).
- **`...-00002-of-00002.gguf`** — **only the engram table**. Its quant is independent of the trunk's.

**Mount the whole folder** (both shards) at `GGUF_DIR`/`/models` — the engine reads shard 2 by
itself. Never mount a single file.

Engram quant bundled per tier (from the repo engram README; RMSE vs BF16):

| Trunk tier | Bundled engram | Engram size | RMSE vs BF16 |
|---|---|---|---|
| UD-Q8_K_XL | Q8_0 | 21.76 GB | 0.0053 |
| **UD-Q6_K_XL** | **Q8_0 — byte-identical to the Q8 tier's table** | 21.76 GB | 0.0053 |
| UD-Q5_K_XL | Q5_1 | 15.36 GB | 0.0377 |
| UD-Q4_K_XL and below | IQ4_NL (all sub-Q5 tiers share this one table) | 11.52 GB | 0.0758 |

Pack totals (trunk shard + engram shard):

| Config | Trunk | Engram | Total | Notes |
|---|---|---|---|---|
| UD-Q4_K_M | 23.7 GB | 11.5 GB IQ4_NL | 35.2 GB | loops on sustained coding work (observed) |
| UD-Q4_K_XL | 24.7 GB | 11.5 GB IQ4_NL | 36.2 GB | same shared IQ4_NL engram |
| UD-Q5_K_XL | 27.8 GB | 15.4 GB Q5_1 | 43.2 GB | minimum recommended for coding |
| **UD-Q6_K_XL + Q8 engram** | 30.45 GB | 21.76 GB Q8_0 | **52.2 GB** | **the stock "speed" config** — Q8 engram with a faster trunk |
| UD-Q8_K_XL | 40.53 GB | 21.76 GB Q8_0 | **62.3 GB** | the stock "intelligence" config |

Mix-n-match is officially supported (unsloth's Engram Guide): any trunk can pair with
`engram-Q8_0.gguf` (21.76 GB) as shard 2 — tensor names/shapes are identical, only the quant type
differs. But note: **the Q6+Q8 combo needs no surgery, it is a stock pack** (UD-Q6_K_XL already
ships the Q8_0 engram).

## 3. Which pack to mount (decision guide)

Observed on the target machine (RTX 3060 12 GB / 32 GB RAM): ~20 tok/s is acceptable; **UD-Q4
degrades into repetition loops after some coding work** — the engram table at IQ4_NL plus the Q4
trunk loses too much for long structured output.

- **Speed-first, still smart:** `UD-Q6_K_XL` (52.2 GB, Q8 engram included). ~25% fewer trunk bytes
  per token than Q8 → faster decode; engram quality identical to the Q8 tier.
- **Maximum intelligence:** `UD-Q8_K_XL` (62.3 GB). Same engram as Q6; the trunk is the only
  difference (Q8 experts vs Q6).
- **Smallest usable:** `UD-Q5_K_XL` (43.2 GB) — works, but its engram is Q5_1 (RMSE 0.0377, 7×
  worse than Q8_0). Below Q5 the shared IQ4_NL engram is what made Q4 loop.

With 32 GB RAM and a 12 GB card, a 52–62 GB pack streams experts from SSD/RAM — put the GGUF folder
on a fast SSD. Set `CONTEXT`/`KV`/`MTP` per `.env.example`; `KV=q8_0` halves KV RAM vs `fp16`.

## 4. The uncensored variants compared (all four are the same base model)

All of these are Qwen4-35B-A3B with **refusals removed by weight editing** — no retraining, no
fine-tune. Intelligence differences come only from (1) how surgical the edit is and (2) the
quantization. Everything else is noise.

| | OpenUncensored (GGUF repo) | AtomicChat | bartowski | SC117 abliterated-UD |
|---|---|---|---|---|
| Edit method | Directional ablation: rank-2 refusal basis per layer (thinking on/off differ, cos≈0.3), `W' = W − 1.5·BBᵀW` on all **78 residual writers, L8–L33**; everything else byte-identical to Qwen | Projected BF16 edit, **scale 1.8** ("stronger"; replaced their old 1.1 build on Dec 5 — *"the stronger edit costs more fidelity than 1.1"*) | Same OpenUncensored model, no edit change of its own | **Same 78-tensor L8–L33 recipe as OpenUncensored**, transplanted from lossless BF16 |
| Quantization | Official llama.cpp conversion (ggml-org recipe); n-gram table Q8_0 (Q5_0 on Q4_K_M); `hc_*`/`ssm_*`/`ple_conv1d` kept BF16; Q4_K_M imatrix | AD2.0/AD1.0 imatrix ladder (IQ2_XXS→Q8_0) | Standard imatrix ladder IQ1_M→BF16, layout files | **Unsloth Dynamic 3.0/UD**: per-tensor imatrix, sensitive tensors preserved |
| Verdict | The reference edit | Stronger edit, measurably more fidelity loss; own quant ladder | Convenience mirror of OpenUncensored in bartowski's ladder | Best quant ladder (UD) on the surgical edit — **the recommended family for this image** |

Practical upshot: prefer the **SC117 abliterated-UD** packs (surgical edit + the best per-tensor
dynamic quantization), and always with the **Q8_0 engram** (Q6/Q8 tiers) — that combination is what
this image is set up for.

## 5. Why this image exists (PolyStrata vs Strata)

Two engines share the PolyStrata name lineage:

- **Strata** (`Niko1221/Strata`, original) — the engine inside upstream's published images
  (`ghcr.io/niko1221/strata`). Slow on this machine.
- **PolyStrata** (`simplexai-labs/PolyStrata`) — ships a **second, faster engine** (`strata-poly`)
  as release tarballs (`strata-poly-linux-x64-cuda13-*.tar.gz`). Fast on this machine.

The upstream GHCR images carry the *Strata* engine only (no `-poly` tags exist; their image labels
point at `Niko1221/Strata`). This repository therefore builds its own images **from the PolyStrata
release tarballs** — nothing compiled — and tags them by the upstream PolyStrata version
(`io.polystrata.upstream` label, e.g. `0.2.20-poly.10`).

### How the engine is kept without recompiling (verified)

`terminal/setup.py` keeps a ready-made engine in `terminal/engine-poly/` instead of downloading or
compiling one when its `BUILD.json` matches the checkout:

- `BUILD.json.src` == `source_hash(ENGINE_SOURCES)` (a SHA-256 fingerprint of the engine's source
  files — content-based, git not needed)
- `BUILD.json.vision_src` == `source_hash(VISION_SOURCES)`
- the card's arch is within `BUILD.json.archs` (the cuda13 tarball: sm_75/80/86/89/120)

Verified in-image for `v0.2.20-poly.10`: `src da0e075dee237a14` ✓ and `vision_src ff10911c24d92e04` ✓
— so first container start is offline-safe: no download, no compile. If you ever pin an
`upstream_ref` whose sources and tarball disagree, setup.py would try to rebuild the engine — which
the runtime image cannot do (no nvcc), so **always build engine tarball + sources from the same tag**
(the workflow guarantees this).
