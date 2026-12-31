# patches/ — this repository's deltas to the upstream PolyStrata sources

`polystrata/` is **not** committed (it is in `.gitignore`): the build workflow clones
simplexai-labs/PolyStrata fresh at the release tag (see `.github/workflows/build-image.yml`). Anything this
repository needs to change in that upstream code — but cannot do through `docker-entrypoint.sh`, the
`compose.yaml`, or the run config — lives here as a git-format patch. The workflow's **"Apply this
repository's patches to the upstream sources"** step applies every `*.patch` in this directory to the clone
with `git apply` right after it is checked out, so the change is baked into the image.

The workflow applies them with `git apply --verbose --directory=polystrata` **from the repository root**,
followed by `git apply --directory=polystrata --reverse --check`, which proves each patch really took
effect — so a stale patch, or a patch that applied nowhere, fails the build instead of shipping an
unpatched image.

> **Do not run `git apply` from inside `polystrata/`.** That folder has no `.git` (the workflow removes it
to keep the build context small), so git finds *this* repository one level up and silently **skips** a
patch whose paths are not relative to that subdirectory — `Skipped patch 'terminal/serve/server.py'.`,
exit 0, build green, image unpatched. That is exactly how run #6 shipped an unpatched `server.py`
(fixed by applying from the root with `--directory=polystrata`).

## Current patches

- **`decensor-core.patch`** — generic any-model decensor support: multi-direction CUDA/HIP
  projection kernel in `engine/src/kernels/cuda/cvec.cu` + `engine/include/strata/kernels/cvec.hpp`;
  `engine/src/poly/decensor_tool.hpp` map loader/writer/extraction; generic model geometry in
  `engine/src/poly/main.cpp` (`<arch>.block_count` / `<arch>.embedding_length`, optional nextn);
  central `Engine::layer_tail_hooked()` in `engine.hpp`/`engine.cpp` so every architecture's
  virtual `layer_tail()` gets projection/capture without per-model loops; `terminal/serve/server.py`
  config/env wiring; generic `terminal/tools/decensor.py` (editable JSON/YAML prompts/languages,
  prompt-hash cache keys, `eval` held-out refusal report); `docs/DECENSOR.md` and
  `docs/decensor-prompts.example.yaml`. Existing `llamAmpere`/SmallTide controlvector maps load by
  geometry (`direction.<layer>` F32 `[n_embd, n_modes]`).  It also carries
  `engine/src/poly/runtime.hpp` (a missing split shard names `--ple-gguf` and the one-folder
  remedy instead of a bare `cannot open <path>`), and `terminal/tools/decensor.py` fails at once
  when the PLE/engram shard is missing, folds the PLE file's identity into the cache key and
  serialises one extraction per cache hash; the extraction subprocess receives the merged engine
  flags, so `--ple-gguf` (user_args) reaches it.
- **`decensor-hooks.patch`** — only architecture-specific guards for delayed residual writes:
  currently `engine/src/poly/qwen4.cpp` disables its FFN residual deferral when decensor capture/apply
  covers the layer. Keep this file tiny: a future model with a deferred write adds its few guard
  lines here; models whose `layer_tail()` writes `r_` synchronously need no per-model change.
- **`api-monitor-durable.patch`** — makes the API request monitor (`/api-monitor`, `GET /api/requests`)
  durable. Upstream keeps the last 100 requests in a RAM `deque` only, so a container restart loses them.
  This patch appends every completed request to a JSONL file (default `/data/api-monitor.jsonl`, the
  `polystrata-data` volume) and reloads it on start, so the history survives a restart. The path is the
  config's `api_monitor_file` or `$API_MONITOR_FILE`; `off`/`none`/empty-with-no-`/data` stays memory-only.
  Touches `terminal/serve/server.py` only.

## Regenerating a patch after an upstream bump
`scripts/refresh-patches.sh <tag>` does the whole job for the two decensor patches: it clones the
tag, applies `api-monitor-durable` as the base, stops at the first conflict (nothing is rewritten,
the workdir is kept for `git apply --3way`), and on success rewrites both decensor patches and
verifies them on a fresh clone exactly like the image build does.  The scheduled *Upstream bump
check* workflow runs it weekly and fails when the patches had to change.  By hand:

1. Clone the new upstream tag and check whether the patched file still contains the patch's context:
   ```sh
   git clone --depth 1 --branch v0.2.20-poly.11 https://github.com/simplexai-labs/PolyStrata.git /tmp/up
   ```
2. If upstream refactored the area, re-apply your change on top of the new `/tmp/up` sources.
3. Produce the patch with repo-relative paths (`a/terminal/serve/server.py`), from a pristine copy to your
   modified copy:
   ```sh
   cd /tmp/up
   git diff > /path/to/this/repo/patches/<name>.patch
   ```
   (Commit the pristine state first, or diff against a clean checkout, so the patch contains only your delta.)
4. Re-run the image build workflow. The "Apply this repository's patches" step fails loudly if the patch no
   longer applies; fix it against the new tag and rebuild.

### Regenerating the split decensor patches

The workflow applies patches alphabetically, so `decensor-core.patch` is generated against
`upstream + api-monitor-durable.patch` (not raw upstream, because both touch `server.py`).
`decensor-hooks.patch` is generated against raw upstream. To rebase:
1. Clone the new upstream tag, apply `patches/api-monitor-durable.patch`, commit it as the base.
2. Copy in the decensor files from this branch (`docs/DECENSOR.md`, `docs/decensor-prompts.example.yaml`,
   engine decensor changes, `terminal/serve/server.py`, `terminal/tools/decensor.py`), then
   `git diff --binary HEAD -- <core files>` → `patches/decensor-core.patch`.
3. In a separate pristine upstream clone, diff `engine/src/poly/qwen4.cpp` (and any future model
   with a deferred write) → `patches/decensor-hooks.patch`.
4. Run the workflow; its reverse-check step fails loudly if any patch did not take effect.

### Tags whose code moved: per-tag directories

Upstream moved files between some tags (e.g. `terminal/serve/server.py` → `server_parts/`,
`main.cpp` CLI parsing → `engine/src/poly/cli_options.cpp`), so one patch text cannot apply to
both tags. When that happens, keep the set for the older tag in a sibling directory named after
its tag — `patches-v0.2.20-poly.18/` here holds the pre-reanchor set that still applies to
v0.2.20-poly.18 — and `build-image.yml` picks it automatically:

```sh
PATCHDIR="patches"   # or patches-$REF when a directory of that exact name exists
git apply --directory=polystrata "$PATCHDIR"/<name>.patch ...
```

A directory is only consulted when its name equals the resolved release tag, so building an older
tag means `upstream_ref=v0.2.20-poly.18` (or that tag as newest) — never a partial mix of sets.
Regenerating against a new tag with moved files: copy this directory layout (`patches/` for the
newest tag, one `patches-<tag>/` per older tag you still build), then re-run
`scripts/reanchor-patches.py <tag>` and fix whatever it names by hand.
