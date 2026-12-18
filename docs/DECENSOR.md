# Runtime decensor (refusal-basis projection) — `abliterated` branch

This repository's `abliterated` branch carries the PolyStrata/Qwen4 runtime **decensor** feature:
a controlvector-style GGUF map projects refusal-basis directions out of the Qwen4 residual
streams while leaving the model weights (including quantized experts) untouched.

```
h <- h - strength * sum_j (h . d_j) d_j
```

Applied after each mapped layer's FFN residual write, for every residual stream. This lets the
KV cache stay at `fp16` (or `q8_0`/`q4_0`) instead of depending on quantized KV to suppress
refusals, and it is the same projection approach used by `llamAmpere` and SmallTide's
`abliterated` branch.

## Branch / image workflow (GitHub Actions)

- Upstream source: `https://github.com/simplexai-labs/PolyStrata`
- Fork/image repo: `https://github.com/yakuza8702/polystrata-docker`
- Feature branch: `abliterated`
- Everything needed for the feature lives in **`patches/decensor.patch`** (applied to the upstream
  checkout by `.github/workflows/build-image.yml`), plus `docker-entrypoint.sh`, `.env.example`
  and `compose.yaml` wiring.
- The workflow is **manual only**. Dispatch it from the `abliterated` branch (Actions → Build
  PolyStrata image → Run workflow, or `gh workflow run build-image.yml --ref abliterated -R
  yakuza8702/polystrata-docker -f force=true`). It clones the upstream release tag, applies
  `patches/*.patch` from the repository root with `--directory=polystrata`, verifies each patch
  with `git apply --reverse --check`, then compiles the patched `strata-poly` in a CUDA 13 devel
  container on the GitHub runner (never on the host). The built image currently publishes the
  upstream version tag and `:latest`.
- When upstream bumps to a new release, regenerate `patches/decensor.patch` against the new tag
  per `patches/README.md`; a stale patch fails the workflow at the apply/check step.

## What the patch changes (source map)

- `engine/src/kernels/cuda/cvec.cu` + `cvec.hpp`: CUDA/HIP multi-direction projection kernel and
  `decensor_upload` / `decensor_clear` / `decensor_active` / `decensor_covers` / `decensor_apply`.
- `engine/src/poly/decensor_tool.hpp`: GGUF controlvector map loader, minimal GGUF v3 writer and
  one-time mean-difference + Gram-Schmidt extraction (`decensor.method=poly_mean_gs_v1`,
  `decensor.modes=think-off,think-on,think-end`).
- `engine/src/poly/main.cpp` + `qwen4.cpp` / `engine.cpp`: CLI `--decensor-map`,
  `--decensor-strength`, `--decensor-extract PROBE OUT`; residual capture hooks and per-layer
  projection.
- `terminal/tools/decensor.py`: probe generation with the model tokenizer/chat template,
  hash-cached extraction orchestration, and `info`/`prepare` helpers.
- `terminal/serve/server.py`: server config/env wiring for `decensor` and automatic extraction on
  first start.
- `docs/DECENSOR.md` inside the upstream patch: engine-level reference documentation.

The patch is Qwen4 (`qwen4exp`) only. Existing `llamAmpere` maps and maps from SmallTide's
`abliterated` branch load directly when the model architecture/geometry matches.

## Entrypoint / config

`docker-entrypoint.sh` writes the decensor setting into **every** model's config on every start
(same idempotent mechanism as `API_MONITOR`/`ANSWER_ROOM`), so set it from `.env`/compose:

| Variable | Default | Meaning |
|---|---|---|
| `DECENSOR` | *(empty)* | `off`/`false`/`0` disables; `auto`/`on`/`1` enables auto-extract + cache; any other value is treated as a path to a map `.gguf`. Empty leaves config untouched. |
| `DECENSOR_STRENGTH` | `1.0` | Positive projection strength; only valid alongside `DECENSOR`. |
| `DECENSOR_CACHE_DIR` | `/data/decensor` inside container | Where auto-extracted maps are cached (on the persistent `/data` volume). |

Example `.env`:

```dotenv
CONTEXT=262144
KV=fp16
DECENSOR=auto
DECENSOR_STRENGTH=1.0
# DECENSOR_CACHE_DIR=/data/decensor
```

Or use a prebuilt/llamAmpere map directly:

```dotenv
DECENSOR=/data/decensor/qwen4-cvec.gguf
```

With `DECENSOR=auto`, a cache miss generates probes, runs the engine once with
`--decensor-extract PROBE OUT`, caches the map, then serves with `--decensor-map`. On a cache hit
startup goes straight to serving. The map path is keyed by model/tokenizer hash.

## Manual extraction / inspection

```bash
# inside the container (paths depend on the mounted model/pack)
python /opt/polystrata/terminal/tools/decensor.py info \
  --model /models/<tier>/<model>-00001-of-00002.gguf

python /opt/polystrata/terminal/tools/decensor.py probe \
  --tokenizer /data/<pack>/tokenizer --out /tmp/probe.bin

python /opt/polystrata/terminal/tools/decensor.py prepare \
  --engine /opt/polystrata/terminal/engine-poly/strata-poly \
  --model /models/<tier>/<model>-00001-of-00002.gguf \
  --tokenizer /data/<pack>/tokenizer \
  --map auto --cache-dir /data/decensor
```

`decensor.py prepare` accepts repeated `--arg` flags for the same engine arguments the config
uses (e.g. `--arg --max-context --arg 262144`). Direct engine flags:

```bash
strata-poly --model model.gguf ... \
  --decensor-map /path/to/map.gguf --decensor-strength 1.0
```

## Caveats for future maintainers

- **Toggle requires reload/restart**; there is no per-request censor switch. Turning decensor off
  cannot make an already weight-uncensored/abliterated checkpoint censored.
- **KV**: decensor is independent of KV quantization; keep `KV=fp16` for best quality, or test
  `q8_0`; only enable it when you want runtime projection.
- **Extraction child** runs with the engine not serving (`dbfb84d` fixed `--decensor-extract` so it
  works without `--serve`/`--tokens`) and releases GPU memory before serving.
- **Map format**: `general.architecture=controlvector`, per-layer F32 tensor `direction.<layer>`
  shaped `[n_embd, n_modes]` (mode-major). SmallTide's `patches/smalltide-decensor.patch` writes
  the same format (with its writer header correctly declaring 11 KV entries; PolyStrata's own
  writer declares 12 while writing 11 — keep this in mind when editing/comparing parsers).
- **Docs in image**: the repository-level doc is this file; the engine patch also installs
  `docs/DECENSOR.md` inside the upstream checkout (see `patches/decensor.patch`).
