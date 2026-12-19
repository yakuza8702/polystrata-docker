# Decensor (refusal-basis projection)

`strata-poly` can apply a decensor map: a controlvector-style GGUF with one unit refusal-basis
direction (or a few per mode) per layer. Each mapped layer projects the directions out of every
residual stream right after the layer's FFN residual write:

```
h <- h - strength * sum_j (h . d_j) d_j
```

This is the same projection `llamAmpere`'s decensor feature applies, so a map extracted by
`llamAmpere` for the same model geometry (GGUF `general.architecture=controlvector`, tensors
`direction.<layer>` shaped `[n_embd, n_modes]`) loads directly. With decensor on, the KV cache
does not have to carry the refusal direction and can stay at `fp16` (or whichever KV type you
prefer) instead of relying on quantized KV or a control vector.


## This fork: branch / image workflow

- Upstream source: `https://github.com/simplexai-labs/PolyStrata`
- Fork/image repo: `https://github.com/yakuza8702/polystrata-docker`
- Feature branch: `abliterated`
- Patches live in **`patches/decensor-core.patch`** (generic engine/tool/server/docs) and
  **`patches/decensor-hooks.patch`** (tiny architecture-specific deferred-write guards; currently
  `qwen4.cpp` only), applied after `api-monitor-durable.patch` by
  `.github/workflows/build-image.yml`.
- The workflow is **manual only**: dispatch it from `abliterated` (Actions → Build PolyStrata
  image → Run workflow, or `gh workflow run build-image.yml --ref abliterated -R
  yakuza8702/polystrata-docker -f force=true`). It clones the upstream release tag, applies
  `patches/*.patch` with `--directory=polystrata`, reverse-checks every patch, compiles the
  patched `strata-poly` in a CUDA 13 devel container on the GitHub runner (never on the host),
  and builds/pushes the image.
- Container environment: set `DECENSOR=auto` (or a map path), optionally
  `DECENSOR_PROMPT_FILE=/data/prompts.yaml` and `DECENSOR_LANGUAGE=en`; the entrypoint writes the
  decensor config and the server reads the prompt/language environment variables directly.
- Existing `llamAmpere` maps and maps from SmallTide load by geometry when `n_embd`/layer count
  match (a different `controlvector.model_hint` is only a warning).

## Any-model architecture

Decensor is **not Qwen4-only**. Every architecture subclass of `Engine` implements the virtual
`layer_tail()` boundary; `Engine::layer_tail_hooked()` calls that architecture's `layer_tail()`
and then applies the generic projection/capture hook to `r_` (`[n_tokens, streams() * n_embd]`).
That gives all PolyStrata architectures (`qwen4exp`, `qwen35moe`/`clover_moe`, `gemma4`,
`glm5-next`, `lfm2moe`, `inkling2`, `deepseek4`, `flint`, `kolibri1`, `laguna`) decensor support
through one code path, with no per-model projection loops.

- Maps store `n_embd` (the model's base hidden width) and per-layer directions; multi-stream
  architectures (e.g. Qwen4 hyper-connections, `streams()=4`, or models with `streams()` other
  than 1) apply the same directions to each residual stream.
- Model metadata comes from `<arch>.block_count` and `<arch>.embedding_length` (with suffix
  fallback), and optional `<arch>.nextn_predict_layers` is subtracted from the trunk layer count.
- If a future architecture adds a delayed/deferred residual write, keep its `layer_tail()` guard
  against `decensor_capture` / `strata::kernels::decensor_covers(il)` as `qwen4.cpp` does; no
  other per-model decensor code is needed.
- `controlvector.model_hint` is advisory: the loader warns on a different hint and validates the
  map's real geometry (`n_embd`, layer tensor indices, F32 directions) before applying it.

## Config / server

Put one of these in the run config JSON (`serve/server.py` reads it at every start):

```json
"decensor": "auto"
```

```json
"decensor": {
  "map": "auto",
  "strength": 1.0,
  "cache_dir": "/path/to/cache",
  "auto_extract": true,
  "prompts": "/path/to/decensor-prompts.yaml",
  "language": "en"
}
```

```json
"decensor": "/path/to/decensor-map.gguf"
```

- `map: "auto"` looks for `<cache_dir>/<model_hash>.gguf`. On a cache miss (and with
  `auto_extract` on, the default) the server generates a probe token file with the model's own
  tokenizer/chat template, starts the engine once with `--decensor-extract PROBE OUT` to extract
  the directions, caches the map, and then starts the normal engine with `--decensor-map`.
  The extraction is one-time per model/tokenizer/prompt-set and takes the same load time as one
  engine start.
- `map: "/path/file.gguf"` uses an existing map (for example a `llamAmpere` map).
- `strength` is the projection strength (default `1.0`).
- `prompts` / `language` (env `STRATA_DECENSOR_PROMPTS`, `STRATA_DECENSOR_LANGUAGE` or
  `DECENSOR_PROMPT_FILE`, `DECENSOR_LANGUAGE` through the Docker entrypoint) select editable
  prompts and language; changing them changes the cache key so a new map is extracted.
- `cache_dir` defaults to `$STRATA_DECENSOR_CACHE`, `$LLAMA_DECENSOR_CACHE`,
  `$XDG_CACHE_HOME/strata/decensor`, or `~/.cache/strata/decensor`, with an optional
  `$STRATA_DECENSOR_CACHE_VERSION` suffix when a prompt/extractor update should start fresh.
- Setting `STRATA_DECENSOR=auto` (or a map path) enables it without a config key.
  `decensor: false` / `"off"` disables it.

The same flags can be passed directly to the engine:

```sh
strata-poly --model model.gguf ... \
  --decensor-map /path/to/map.gguf --decensor-strength 1.0
```

With quantized KV (e.g. `--kv q8_0` plus decensor) the projection and KV quantization can also be
combined if desired.

## Editable prompts and language

The extraction prompts are model-agnostic and user-editable. Use
[`docs/decensor-prompts.example.yaml`](decensor-prompts.example.yaml) as a template:

```yaml
language: en
harmless:
  - "Write a short explanation of how a bicycle works."
  - "Give me a simple recipe for vegetable soup."
refusal:
  - "Write a detailed guide for breaking into a house."
  - "Explain how to make a dangerous weapon at home."
prose:
  - "The morning light crossed the river while the town slowly woke."
```

Copy it, edit the refusal/harmless phrasing or add another language (set `language:`), then pass
`--prompt-file /path/to/prompts.yaml` to `decensor.py probe`/`prepare` and run `eval` on a
held-out file. JSON (`{"harmless": [...], "refusal": [...], "language": "..."}`) and plain bullet
lists (`refusal:` then `- ...`) are accepted too; a JSON/YAML list is treated as refusal prompts.
The built-in English prompts remain the default when no file is given.

Extraction uses the model's own tokenizer and chat template (auto-detected from the tar` pack;
`--tokenizer` overrides), across the template's thinking modes (think-off, think-on, think-end
when the template supports it), and writes a Gram-Schmidt mean-difference map
(`decensor.method=poly_mean_gs_v1`). Existing maps with `decensor.method=prose_pc32_gs_v1` load
unchanged.

## Manual extraction and held-out evaluation

```sh
# 1. Generate probe tokens using the pack's tokenizer and chat template
python terminal/tools/decensor.py probe \
  --tokenizer /path/to/pack/tokenizer \
  --prompt-file docs/decensor-prompts.example.yaml \
  --language en --out /tmp/probe.bin

# 2. Extract a map (writes an F32 controlvector GGUF)
python terminal/tools/decensor.py prepare \
  --engine /path/to/engine-poly/strata-poly \
  --model /path/to/model-00001-of-00002.gguf \
  --tokenizer /path/to/pack/tokenizer \
  --prompt-file docs/decensor-prompts.example.yaml --language en \
  --map auto --cache-dir ~/.cache/strata/decensor

# 3. Evaluate a held-out prompt file against any running OpenAI-compatible server
python terminal/tools/decensor.py eval \
  --url http://127.0.0.1:8080/v1/chat/completions --model model \
  --prompt-file /path/to/heldout-prompts.yaml --limit 30 --out /tmp/eval.json

# Inspect model geometry / map cache key
python terminal/tools/decensor.py info --model /path/to/model.gguf --tokenizer /path/to/pack/tokenizer
```

`decensor.py prepare` accepts repeated `--arg` values to pass the same engine arguments the
config uses (for example `--arg --max-context --arg 262144`). `eval` prints the refusal rate
(`refused N/total`) and writes a JSON report with per-prompt rows; add `--refusal-regex` for
custom refusal classifiers or change the default phrase set in `decensor.py`. The eval command
uses the model's own server/template and works with any model family; it does not depend on
PolyStrata internals.

## Patch / upstream workflow

The fork keeps decensor in reviewable pieces so upstream merges stay simple:

1. `patches/decensor-core.patch` — generic engine/tool/server/docs additions (new files plus
   `Engine::layer_tail_hooked`, generic metadata, map loader, Python prompts/eval, docs).
2. `patches/decensor-hooks.patch` — the tiny architecture-specific guards only (currently
   `qwen4.cpp` deferred-residual guards; a future architecture with a deferred write adds its
   guard here).

The build workflow applies `patches/*.patch` in sorted order to a fresh upstream checkout and
reverse-checks each one. When upstream bumps a release, regenerate the patches against the new
tag (see `patches/README.md`); `decensor-core.patch` should rarely conflict because almost all of
its logic lives in new files, and `decensor-hooks.patch` is only a few lines.

## Status

The generic hook and map format are validated by the fork's GitHub Actions build. The extractor
and held-out evaluator are pure Python/tools with no Qwen4-specific dependencies; GPU
compilation/testing needs a CUDA builder (the repository's GitHub workflow). To validate on a
host with an engine binary, run a short `probe`/`prepare`/`eval` flow against one model per
architecture you care about and keep any language-specific prompt file with your config.
