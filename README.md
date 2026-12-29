# polystrata-docker — PolyStrata container images built on GitHub Actions

**PolyStrata** ([simplexai-labs/PolyStrata](https://github.com/simplexai-labs/PolyStrata)) with
**Qwen4-35B-A3B** support, as a container image built **on GitHub's runners** from the upstream's
**ready-made engine** — nothing is compiled, so a build takes minutes. This is the *fast* `strata-poly`
engine, not the original Strata one.

> **Note**: This is a simplexai-labs project. Upstream images at `ghcr.io/niko1221/strata` carry the
> original Strata engine (slow on this machine) and lag behind. This repository rebuilds from
> **PolyStrata** releases (`strata-poly` engine) on demand, tags them by upstream version, and uses
> a GitHub connector for pushes.

```
ghcr.io/yakuza8702/polystrata-docker:0.2.20-poly.10   <- the upstream PolyStrata version
ghcr.io/yakuza8702/polystrata-docker:latest           <- always the newest build
```

Every build fetches the **newest** upstream release automatically and takes exactly that release's
prebuilt engine tarball (`strata-poly-linux-x64-cuda13-*.tar.gz`, e.g.
`strata-poly-linux-x64-cuda13-ba2ae79b8a871167.tar.gz` from `v0.2.20-poly.10`) plus the same tag's
sources (the Python Terminal). The image tag equals the upstream version, so you can always tell
which build you are running.

## Documentation (read before choosing a pack or a run flag)

- **[docs/QWEN4-MODEL.md](docs/QWEN4-MODEL.md)** — what Qwen4-35B-A3B actually is (MoE trunk +
  20.5B engram/PLE table + MTP), the 2-shard GGUF layout, which quant/engram combination to mount
  and why (Q4 loops on coding work; Q6+Q8 = the stock speed config; Q8+Q8 = intelligence), the
  four uncensored variants compared, and why this image uses the PolyStrata `strata-poly` engine
  instead of the upstream Strata images.
- **[docs/RUNTIME.md](docs/RUNTIME.md)** — why the run command needs
  `--ulimit memlock=-1:-1`, `--shm-size 2g` and `--stop-timeout 120`, the host requirements
  (driver 580+, container toolkit, SSD), and how first start / health checks behave.
- **[docs/DECENSOR.md](docs/DECENSOR.md)** — the `abliterated` branch runtime decensor
  (refusal-basis projection) workflow: `patches/decensor.patch`, GitHub Actions build, `DECENSOR`
  env/config/auto-extraction, map compatibility and maintainer notes.

## How the image is put together

The workflow (`.github/workflows/build-image.yml`) assembles a build context and runs the
`Dockerfile` in this repository — no engine compile anywhere:

| Piece | Where it comes from | In the image |
|---|---|---|
| `strata-poly` + `strata-vision` engine (CUDA 13, sm_75/80/86/89/120) | the upstream **release tarball** | `/opt/polystrata/terminal/engine-poly/` |
| Terminal: `setup.py`, `serve/server.py` (the OpenAI/Anthropic API server), tools | upstream **checkout of the same release tag** | `/opt/polystrata/` |
| Python venv with the pinned `requirements.txt` | built at image build time | `/opt/polystrata/terminal/.venv` |
| CUDA runtime libs (`libcublas.so.13`, `libcudart.so.13`) | `nvidia/cuda:13.0.3-runtime-ubuntu24.04` base | system |
| entrypoint (first-start pack prep, then serve) | this repository | `/usr/local/bin/docker-entrypoint.sh` |

The engine's `BUILD.json` matches the checkout's source hash, so `setup.py` on first start
**keeps the baked-in engine** — no download, no compile, works offline. Your GGUFs are mounted at
`/models`; the prepared pack (expert profile, tokenizer) and the MTP layer live in the `/data`
volume, so rebuilding or recreating the container never redoes them.

## Build it

**Builds are manual only — nothing builds by itself on a push.** A user or an LLM starts every build:

- **Actions → Build PolyStrata image → Run workflow**, or from a terminal/agent:

```sh
gh workflow run build-image.yml -R yakuza8702/polystrata-docker            # newest upstream release
gh workflow run build-image.yml -R yakuza8702/polystrata-docker -f upstream_ref=v0.2.20-poly.10   # pinned tag
gh workflow run build-image.yml -R yakuza8702/polystrata-docker -f force=true                      # rebuild a published version
```

Inputs: `upstream_ref` pins a release tag (empty = the newest), `force` rebuilds even when that
version is already in ghcr.io, `push` off = a dry run (build only, nothing published).
A run skips versions that are already in ghcr.io, so re-running the same version costs nothing.

To build the image locally the same way (Linux x86-64 with Docker):

```sh
git clone --depth 1 --branch v0.2.20-poly.10 https://github.com/simplexai-labs/PolyStrata.git polystrata
rm -rf polystrata/.git
gh release download v0.2.20-poly.10 --repo simplexai-labs/PolyStrata \
  --pattern 'strata-poly-linux-x64-cuda13-*.tar.gz' --dir /tmp/eng
mkdir -p engine && tar -xzf /tmp/eng/strata-poly-linux-x64-cuda13-*.tar.gz -C engine
docker build -t polystrata .        # needs polystrata/ and engine/ next to the Dockerfile
```

## Run it

```sh
cd polystrata-docker
cp .env.example .env       # set GGUF_DIR (a folder with BOTH GGUF shards) and API_KEY
docker compose up -d
docker compose logs -f     # first start prepares the pack (minutes), then serves
```

Or without compose:

```sh
docker run -d --gpus all -p 127.0.0.1:8080:8080 \
  --ulimit memlock=-1:-1 --shm-size 2g --stop-timeout 120 \
  -v polystrata-data:/data -v /path/to/UD-Q6_K_XL:/models:ro \
  -e API_KEY=$(openssl rand -hex 24) \
  ghcr.io/yakuza8702/polystrata-docker:latest
```

Then:

```sh
docker ps                                       # healthy once the model is loaded
curl -H "Authorization: Bearer $(grep ^API_KEY .env | cut -d= -f2)" \
  http://127.0.0.1:8080/v1/chat/completions -d '{"model":"qwen4","messages":[{"role":"user","content":"hi"}]}'
```

Host requirements: NVIDIA driver **580+** (CUDA 13), NVIDIA Container Toolkit, and disk/RAM for the
model — a Q6+Q8 or Q8+Q8 Qwen4 pack is 52–62 GB and streams from SSD/RAM on smaller cards.
`--ulimit memlock=-1:-1` lets the engine pin RAM; `--stop-timeout 120` lets it unload cleanly.

### Settings (environment variables)

| Variable | Default | Meaning |
|---|---|---|
| `GGUF_DIR` | `/models` | the mounted folder: one model's GGUF shards, or a root of tier folders — every direct subdirectory with a `*-00001-of-*.gguf` is one model (see *Multiple models*) |
| `CONTEXT` | `131072` | max context tokens (`400000` ran on 32 GB RAM with streaming) |
| `KV` | `q8_0` | `fp16` (best) \| `q8_0` \| `q4_0` (least RAM) |
| `MTP` | `off` | `on` = use the model's MTP draft layer |
| `VISION` | `no` | `yes` = also serve picture inputs |
| `PARALLEL` | setup's choice | engine batch slots |
| `KV_RESIDENT` | *(empty)* | attention-cache rows kept in VRAM, the rest streams from RAM (e.g. `32768`). The fix for `not enough VRAM to grow the attention cache` on long contexts; setup never adds it for Qwen4 on its own, the entrypoint injects it as a `user_arg` |
| `API_MONITOR` | *(empty)* | `on` = keep the last 100 requests' prompts and answers in memory, readable at `/api-monitor` and `GET /api/requests`. The engine log carries **no reply text**, so this is the only way to see what the model actually wrote. Setup has no flag for it, so the entrypoint writes it into the config after setup — it would not survive a recreate otherwise. In memory only: lost on restart |
| `ANSWER_ROOM` | `true` (server default) | `false` = turn the answer room off: a thinking reply is no longer wrapped up at 3/4 of its token budget (`max_tokens`, else the context) to leave room for the answer — thinking runs to the budget/context end (long-horizon tasks, or when your harness has its own loop guard). The entrypoint writes `"answer_room"` into every model's config on every start, so it is set from `.env` alone — no editing any `.json` inside the container. Empty = the server default (on) |
| `DECENSOR` | *(empty)* | `abliterated` branch: `off` disables, `auto`/`on` enables runtime refusal-basis projection with one-time auto-extracted map cached on `/data`, or a path to a compatible GGUF map (`llamAmpere`/SmallTide format). Written into every model config on every start. See `docs/DECENSOR.md`. |
| `DECENSOR_STRENGTH` | `1.0` | Projection strength for `DECENSOR` (must be > 0; only valid with `DECENSOR` set) |
| `DECENSOR_CACHE_DIR` | `/data/decensor` | Cache folder for auto-extracted decensor maps (inside the container, persisted by the `/data` volume) |
| `EXTRA_SETUP_FLAGS` | *(empty)* | space-separated `setup.py` flags appended to the first-start setup call — e.g. `--vram-reserve-mib 1536 --kv-streaming on`. Only effective on first start / recreate; a flag here wins over the explicit vars above. Allowed flags derived from the installed `setup.py --help` at start (catalogue: docs/RUNTIME.md) |
| `EXTRA_USER_ARGS` | *(empty)* | space-separated engine (`strata-poly`) flags written into the run config's `user_args` after setup — e.g. `--conversation-cache-mib 0 --stage-read-mib 512 --vram-pool`. `user_args` is carried over by setup.py across recreates, so these survive and are deduped on every start. Allowed flags derived from the installed `strata-poly --help` at start (catalogue: docs/RUNTIME.md) |
| `MODEL_DEFAULT` | *(empty)* | which detected model to serve when several are mounted: its config file name, config stem, `model_name` or `display_name`, exactly (case aside) — the same names a request's `"model"` may use. Empty = the newest config (the old behaviour) |
| `LAZY_LOAD` | `on` | `on` = write `lazy_load` + `switch_on_request` into the served config: the server starts idle, and the first request — naming whichever installed model it likes — loads it. `off` = the default model loads at start (the old behaviour) |
| `LOG_DIR` | *(empty)* | a folder inside the container where **every** model's engine log (`strata-*.log`) is written: the entrypoint points each `strata-*.json`'s `"log"` there, so one bind mount collects all logs and adding a model needs no new mount. The compose file sets `/logs` and mounts `./polystrata-logs` (host path overridable via `POLYSTRATA_LOGS`); empty = the old behaviour, logs stay inside the container filesystem |
| `PORT` / `HOST` | `8080` / `0.0.0.0` | listen address |
| `API_KEY` | *(empty)* | key clients must present |

### Multiple models and on-demand switching

Point `GGUF_DIR` at a **root folder** whose direct subdirectories each hold one model's
GGUF shards, and every model is detected, set up and served alongside the others:

```
/srv/models/polystrata-model/          <- GGUF_DIR, mounted at /models:ro
├── Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS/     <- one tier: *-00001-of-*.gguf + its siblings
│   ├── Qwen4-...-IQ3_XXS-00001-of-00002.gguf
│   ├── Qwen4-...-IQ3_XXS-00002-of-00002.gguf   (PLE/engram shard)
│   └── mmproj-BF16.gguf                          (hardlink, for VISION=yes)
├── Qwen4-35B-A3B-abliterated-UD-Q5_K_XL/
│   └── ... same pattern
└── Qwen4-35B-A3B-vision-file/         <- no *-00001 shard → skipped automatically
    └── mmproj-BF16.gguf               (the shared source of the hardlinks)
```

- Each tier folder is set up on first start (and re-set up after a container recreate —
  the configs live in the container filesystem, the packs on the `/data` volume make the
  re-run cheap: no downloads, no compile). A tier whose config already exists is skipped.
- With `VISION=yes`, every tier folder needs its own `mmproj-BF16.gguf` **before** the
  first setup (setup with `--custom-gguf` reads it from the folder and cannot write to a
  read-only mount). One file in the vision folder, hardlinked into each tier, costs zero
  extra space; the same trick shares the byte-identical PLE `-00002` shard across tiers
  (verify `sha256sum` first — `--custom-gguf` skips SHA checks).
- Requests name any installed model — its `model_name`, `display_name` or config file
  name, exactly, case aside (e.g. `"model":"Qwen4-35B-A3B-abliterated-UD-Q5_K_XL"`).
  All installed models appear in `GET /v1/models`; a request naming one loads it and the
  engine restarts onto it (~8–16 s), so only one model is ever in memory.
- `LAZY_LOAD=on` (default): the server starts with nothing loaded; the first request —
  or `POST /v1/load {"model":"..."}` — loads the named model. `MODEL_DEFAULT` picks
  which config is served when several are mounted (empty = the newest, as before).
- The first model's setup prints the whole init (banner, PC check, packages, engine);
  later models print only their own section, so the instructions do not repeat once per
  model folder.

### One folder for every log

Each model's engine log is `strata-<model>.log`, written next to its config inside the
container — and lost on recreate. Set `LOG_DIR` to a folder (the compose file mounts it at
`/logs`, host folder `./polystrata-logs`, host path overridable via `POLYSTRATA_LOGS`):
the entrypoint points every model's config at it, so **one bind mount holds every log** —
including a model added later, whose setup regenerates its config and the entrypoint moves
it again. `tail -F polystrata-logs/strata-*.log` then watches all models at once. The
setup/init output itself stays in `docker logs polystrata`.

### Advanced flags

Every engine and setup flag runs at its documented default when unset; the two passthrough variables
above are how you override any of them without hand-editing the config. Rules of thumb:

- **Engine-only flags belong in `EXTRA_USER_ARGS`**, not `EXTRA_SETUP_FLAGS`: `setup.py` regenerates
  `args` from scratch on every recreate, but carries `user_args` over — and hand-set `user_args` win
  over generated ones. The entrypoint injects them into `user_args` after setup and removes the old
  occurrence of each flag first, so a changed value is applied cleanly on every recreate.
- Flags available in both places (e.g. `--vram-reserve-mib`) can go in either; never set the same flag
  in both lists — the `EXTRA_SETUP_FLAGS` copy is appended last and wins at setup time.
- Keep `PARALLEL=1` on small cards: in engine 0.1.66 `--batch N > 0` zeroes `--kv-resident`, forcing
  the whole context into VRAM (`no VRAM for a prompt's buffers`). Exposing the flags does not change
  that engine rule.

Full flag-by-flag catalogue (what each argument does, with defaults): **docs/RUNTIME.md § "Advanced
flags"** — or `setup.py --help` / `strata-poly --help` inside the container.

## First push: make the package public

The first workflow run creates `ghcr.io/yakuza8702/polystrata-docker` as a **private** package.
Either `docker login ghcr.io -u yakuza8702` on your server (a classic PAT with `read:packages` is
enough), or make it public once — **github.com → Packages → polystrata-docker → Package settings →
Change visibility → Public** — then `docker pull` works without a login.

## Why not the upstream images

Upstream publishes images too (`ghcr.io/niko1221/strata`), but they carry the **original Strata
engine** — slow on this machine — and they lag behind. This repository rebuilds from the
**PolyStrata** releases (`strata-poly` engine) on demand, tags them by upstream version, and you
control everything.

## Troubleshooting

| Symptom | Fix |
|---|---|
| A manual run is skipped instantly | That version tag already exists in ghcr.io. Re-run with `force=true`. |
| `no .gguf files in /models` | The mount is empty or points at the wrong folder — it must contain BOTH shards (`-00001-of-00002.gguf` and `-00002-of-00002.gguf`), directly or in its tier subdirectories. |
| `strata-poly: cannot open …-00002-of-00002.gguf` | The PLE/engram shard is not beside the first shard. The entrypoint now finds it under `/models` and adds `--ple-gguf` by itself, or the decensor names the missing file at startup; put both shards in one folder, or set `EXTRA_USER_ARGS=--ple-gguf /abs/path`. |
| A mounted model never appears in `/v1/models` | Its folder has no `*-00001-of-*.gguf` (only the second shard, or only an mmproj) — the tier is skipped at startup; check `docker logs polystrata` for the folder list. |
| The container stays unhealthy for a long time | Normal on first start: the pack is being prepared and the model loaded. Watch `docker logs polystrata`. |
| `docker pull` says *not found* / *denied* | The package is still private: see "First push" above. |
| The engine errors at start about the driver | The host driver is older than CUDA 13's (580+). |
| Qwen4 answers loop or feel dumber | The quant is too small for coding work — use UD-Q5_K_XL or UD-Q6_K_XL with the Q8_0 engram shard. |
