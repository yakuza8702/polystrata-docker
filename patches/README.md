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

- **`decensor.patch`** — adds the decensor feature to `strata-poly` (refusal-basis projection map):
  a multi-direction CUDA/HIP kernel and loader in `engine/src/kernels/cuda/cvec.cu` + `cvec.hpp`,
  CLI `--decensor-map` / `--decensor-strength` and one-time `--decensor-extract PROBE OUT` in
  `engine/src/poly/main.cpp` + `decensor_tool.hpp`, residual capture hooks in `qwen4.cpp` /
  `engine.cpp`, extraction tool `terminal/tools/decensor.py` (probe generation with the model's
  tokenizer/chat template, hash-cached extraction orchestration), server config/env wiring in
  `terminal/serve/server.py`, and `docs/DECENSOR.md`. Existing `llamAmpere` controlvector maps
  load directly (F32 `direction.<layer>` `[n_embd, n_modes]`). Because this patch changes
  `engine/src`/`engine/include`, `.github/workflows/build-image.yml` compiles the patched
  `strata-poly` in a CUDA 13 devel container on the GitHub runner and stamps the new source
  hash into `engine/BUILD.json`; the workflow never compiles on the local host.
- **`api-monitor-durable.patch`** — makes the API request monitor (`/api-monitor`, `GET /api/requests`)
  durable. Upstream keeps the last 100 requests in a RAM `deque` only, so a container restart loses them.
  This patch appends every completed request to a JSONL file (default `/data/api-monitor.jsonl`, the
  `polystrata-data` volume) and reloads it on start, so the history survives a restart. The path is the
  config's `api_monitor_file` or `$API_MONITOR_FILE`; `off`/`none`/empty-with-no-`/data` stays memory-only.
  Touches `terminal/serve/server.py` only.

## Regenerating a patch after an upstream bump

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