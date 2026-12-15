# Runtime flags and host requirements — why each one exists

The run commands in the README carry three flags that look optional but are not. Each overrides a
**Docker default that is too small for a 50–62 GB model engine**. They come from PolyStrata's own
upstream docs (`docs/DOCKER.md`, `Dockerfile.rocm` comments) — tested values, not guesses.

```sh
docker run -d --gpus all -p 127.0.0.1:8080:8080 \
  --ulimit memlock=-1:-1 --shm-size 2g --stop-timeout 120 \
  -v polystrata-data:/data -v /path/to/UD-Q6_K_XL:/models:ro \
  -e API_KEY=... ghcr.io/yakuza8702/polystrata-docker:latest
```

## `--ulimit memlock=-1:-1` — unlimited locked (pinned) memory

- `memlock` caps how much RAM a process may **pin** — lock so the kernel never swaps it out.
  Docker's default is tiny (64 KB on many hosts, 8 MB on some).
- The Strata engine **pins tens of GB of RAM**: pinned host buffers for fast GPU transfers, plus
  its mmap'd file tier that streams the experts/engram from SSD.
- With the default limit, `mlock`/`cudaHostAlloc` calls fail → the engine refuses to start, or
  silently falls back to a much slower unpinned path.
- `-1:-1` = soft and hard limit unlimited.
- Corollary (upstream, verbatim): **do not put a memory limit (`-m`) on the container** —
  PolyStrata plans from `/proc/meminfo`, which reports the *host's* total RAM, and loads 32–62 GB.
  A capped container makes it mis-plan.

## `--shm-size 2g` — shared memory bigger than Docker's 64 MB default

- Docker gives every container **64 MB of `/dev/shm`** by default — fine for web apps, useless here.
- The server (`terminal/serve/server.py`) and the engine exchange tensors and results through
  shared memory, with the conversation cache and multiple batch slots (`PARALLEL`).
- Under real load a 64 MB shm fills up → "No space left on device" errors, stalled requests.
- 2 GB is upstream's tested value for single-GPU Qwen4 serving.

## `--stop-timeout 120` — two minutes to shut down, not ten seconds

- On `docker stop`, Docker sends SIGTERM and waits **10 s by default**, then SIGKILL.
- Unloading a 40–62 GB model takes longer: unpinning/flushing the pinned RAM, tearing down the
  mmap'd shards, finishing in-flight state. Upstream's `Dockerfile.rocm` says it verbatim:
  *"Docker's default 10 seconds is too short for a big model."*
- Killed mid-unload → dirty state in the `/data` pack or the engine log; the next start may
  re-prepare or complain.
- In `compose.yaml` the same setting is `stop_grace_period: 2m`.

## Host requirements

| Requirement | Why |
|---|---|
| NVIDIA driver **580+** | the engine is CUDA 13 (`libcudart.so.13`, `libcublas.so.13` are in the image; `libcuda.so.1` comes from the driver) |
| NVIDIA Container Toolkit | passes the GPU (`--gpus all`) and the driver library into the container |
| Fast SSD for the GGUF folder | on a 12 GB card / 32 GB RAM host, a 52–62 GB pack streams experts from SSD every token |
| ~83 GB+ free disk (image + volume) | image ~5 GB; the `/data` pack (expert profile, tokenizer, MTP layer) is small, but keep room for logs |

## Container health / first start

- The image's `HEALTHCHECK` polls `/health` every 30 s with a **900 s start period**: the port only
  opens after the model is loaded and the pack prepared — minutes on first start. A too-short start
  period would mark a healthy-but-loading container unhealthy and a restart policy (`restart:
  unless-stopped` in compose) would kill it mid-work.
- First start runs `setup.sh` (prepare pack → config → serve). Later starts in the same container
  skip setup; a recreated container re-runs it, but engine, venv and the `/data` pack are already
  there, so it only rewrites the config — no downloads, no compile (see `QWEN4-MODEL.md` §5).

## Advanced flags: `EXTRA_SETUP_FLAGS` and `EXTRA_USER_ARGS`

Every engine and setup flag runs at its documented default when unset. Two generic variables let you
override any of them from `.env`/compose without hand-editing the run config:

| Variable | Goes to | When it applies |
|---|---|---|
| `EXTRA_SETUP_FLAGS` | appended to the `setup.py` call on **first start / recreate** | space-separated `setup.py` flags, e.g. `--vram-reserve-mib 1536 --kv-streaming on` |
| `EXTRA_USER_ARGS` | written into the run config's **`user_args`** after setup, on **every start** | space-separated engine (`strata-poly`) flags, e.g. `--conversation-cache-mib 0 --stage-read-mib 512 --vram-pool` |

Why `user_args` and not the setup call for engine flags: `setup.py` **regenerates `args` from scratch
on every container recreate**, so anything only in `args` is lost. It **carries `user_args` over**
(`strata_control/user_args.py`: options you set by hand are kept and win over generated ones — upstream
release notes 0.2.1, "Your own engine settings stay"). The entrypoint injects `EXTRA_USER_ARGS` into
`user_args` after setup, removing any previous occurrence of each flag first, so the injection is
idempotent across recreates and a changed value replaces the old one. This is the same mechanism the
`KV_RESIDENT` and `API_MONITOR` env vars use.

The server's loop-protection run-config keys are env vars too, written into **every** config on every
start the same way: `REASONING_LOOP_RECOVERY=stop|recover|wrap|off` (end a reply whose reasoning repeats
whole passages / restart it once with looser sampling / close the thinking and answer — `wrap` needs
upstream poly.14+ / explicitly false), `REPEAT_STOP_TOKENS=N` (end a reply when one token repeats N times
in a row; server default 256, 0 = off) and `REASONING_BUDGET_TOKENS=N` (cap every request's thinking at N
tokens, then wrap up and answer; 0 = no cap, a request's own budget still wins). Empty/unset leaves the
config's choice untouched, so an image with none of them set runs exactly as before.

`ANSWER_ROOM=true|false` is written into every config the same way (`"answer_room": true|false`):
on by default (an absent key reads as on), a thinking reply with no budget of its own is wrapped up
once thinking reaches 3/4 of its token budget — `max_tokens` when the request gives one, else the
context — so the answer has room. `ANSWER_ROOM=false` turns that off: thinking runs until the
budget/context ends it, for long-horizon tasks or when your harness has its own loop guard. Empty/unset
leaves the config's choice untouched, so a hand-edited `"answer_room": false` also keeps working.

Validation: the allowed flags are **derived at start from the installed tools themselves** —
`setup.py --help` for `EXTRA_SETUP_FLAGS`, `strata-poly --help` (the engine the config names) for
`EXTRA_USER_ARGS` — so whatever the current release accepts is accepted without editing the
entrypoint; a baked-in copy of the catalogues below is only a fallback if `--help` cannot be read.
Unknown flags, values with shell metacharacters or glob characters, and flags given without a
leading `--` are refused with an error, so a typo fails loudly instead of silently changing the run.

Rules of thumb:

- Engine-only flags → `EXTRA_USER_ARGS`. Setup-time choices (packing, RoPE, KV format, vision,
  drafter) → `EXTRA_SETUP_FLAGS` or the explicit env vars (`CONTEXT`, `KV`, `MTP`, `VISION`, …).
- A flag available in both places can go in either; never set the same flag in both lists — the
  `EXTRA_SETUP_FLAGS` copy is appended after the explicit vars and wins at setup time.
- `PARALLEL=1` on small cards: in engine 0.1.66 `--batch N > 0` zeroes `--kv-resident`, forcing the
  whole context into VRAM (`no VRAM for a prompt's buffers` / `not enough VRAM to grow the attention
  cache`). Exposing the flags does not change that engine rule.

### Engine flag catalogue (`strata-poly --help`, engine 0.1.66)

Where = `setup` (a `setup.py` flag) / `user` (write to config `user_args`) / `env` (explicit env var).

**Placement / CPU**

| Flag | Default | What it does |
|---|---|---|
| `--max-context N` | 8192 | tokens the attention caches hold (setup: `--context`) |
| `--threads N` | 70% of usable CPUs | CPU threads for experts not in VRAM |
| `--vram-reserve-mib N` | card/32 (256–768), more when RAM is tight | VRAM left free beside the expert cache; deducted before cache sizing |
| `--vram-pool` | off | claim VRAM once at load, move it between expert and attention caches (needs VMM) |
| `--layer-split S` | first card alone | split layers across CUDA devices, `20` or `20,30` (setup: `--layer-split`) |
| `--expert-gpu N` | none | device N holds routed experts the first card cannot |
| `--expert-gpu-reserve-mib N` | 512 | VRAM that device keeps free |
| `--expert-profile FILE` | none | expert use counts: read to choose cached experts, written back on exit |
| `--no-gpu-experts` | off | keep every routed expert on CPU (frees VRAM, much slower) |
| `--any-node` | off | allow CPU threads on any NUMA node |
| `--pin-workers MODE` | off | pin CPU threads: `auto` or a list like `2,4,6-9` |

**Drafting / window**

| Flag | Default | What it does |
|---|---|---|
| `--window N` | 8 (4 for GLM 5.3 Flash) | most tokens through the model while writing; guesses count toward a win; 1 = no guesses |
| `--lookup N` | 3 (0 = never) | guess tokens following an earlier repeat of the last N+ tokens |
| `--no-draft` | off | do not run the draft block (setup: `--mtp off`) |
| `--draft-model PATH` / `--dflash2 PATH` | none | external `.gguf` drafter or Qwen4 DFlash2 directory (setup: `--drafter`) |
| `--draft-vocab N` | all tokens | vocabulary prefix the drafter may guess (setup: `--draft-vocab`) |
| `--no-graphs` | off | launch kernels one by one instead of replaying a CUDA graph |

**KV cache / memory**

| Flag | Default | What it does |
|---|---|---|
| `--kv-whole` | off | give attention caches VRAM for the whole context at load (2×100k cannot fit a 12 GB card) |
| `--kv-resident N` | 0 = all in VRAM | attention-cache cells resident in VRAM, rest streamed from pinned host RAM — env `KV_RESIDENT`, **only with `PARALLEL=1`** |
| `--kv fmt` | fp16 | cache format: `fp16` unchanged; `q8_0` half VRAM; `q4_0` 47% smaller host/PCIe with `--kv-resident` — env `KV` |
| `--basinkv` + `--basinkv-resident/cap/index/kv-quant/alpha/beta` | off | BasinKV sparse KV: FP16 hot slab in VRAM, full history in pinned RAM with GPU block index (approximate — off for exact >256k) |
| `--expert-swaps N` | 64 (max 256; 0 = fixed cache) | experts on their way into VRAM while answering, replacing less-used ones |
| `--ram-experts-mib N` | all if they fit in free RAM | RAM held for experts outside VRAM during answers; -1 = all |
| `--lock-experts` | off | pin experts outside VRAM so the OS cannot reclaim |
| `--cold-lut` / `--cold-q2-lut` | off | repack RAM-resident cold experts into T-MAC LUT format (q2 = 2-bit) |

**Prompt reading / staging**

| Flag | Default | What it does |
|---|---|---|
| `--prompt-batch N` | 1024 | prompt tokens read at a time; ~1.4 MiB VRAM each |
| `--stage-mib N` | 128 on NVIDIA | VRAM buffer experts outside the cache pass through in a prompt batch |
| `--stage-ahead N` | 1024 (0 = never) | from N tokens, copy those experts before routing |
| `--stage-ring 0\|1` | 0 | two-half staging buffer, copied while the previous is multiplied; no extra VRAM |
| `--stage-next 0\|1` | 0 | with ring: widen to two layers, copy the next layer while this one multiplies |
| `--stage-read-mib N` | 2048 with 128 MiB stage (0 = never) | staging buffer for a multi-batch prompt read, borrowed from expert cache |
| `--cpu-share F` | timing-derived (0 = none) | share of offloaded experts the CPU computes meanwhile |
| `--prompt-cache N` / `--prompt-cache-every N` | 6 / 2048 | checkpoints kept per conversation (~150 MB RAM each) |
| `--conversation-cache-mib N` | 0 = off (`auto` = 40% of free RAM, max 8192) | RAM for parked conversations so several chats take turns without a reread |
| `--conversation-cache-slots N` | 4 | max parked conversations |
| `--conversation-cache-min-tokens N` / `--conversation-cache-min-free-mib N` | 1024 / 2560 | park only longer conversations, only while this much RAM stays free |
| `--pinned-session FILE` | none | keep a session file's conversation as a system prompt read once, never pushed out |
| `--pin-dir DIR` / `--pin-cache-mib N` | none / unlimited | directory for named `<name>.bin` prefix pins; RAM limit for them |

**Batch / verification**

| Flag | Default | What it does |
|---|---|---|
| `--batch N` / `--slots N` | 0 = one at a time (max 16) | N answers written together, each its own sequence — env `PARALLEL`; **>0 cancels `--kv-resident`** in 0.1.66 |
| `--batch-mtp` | off | with batch + draft block: each slot verifies its own proposal |
| `--check-batch K` / `--check-stagger` | none / off | verification only: answer K prompts alone and together, compare token by token |

**Server tokens / sampling / debug** (`--tokens` mode mostly)

| Flag | Default | What it does |
|---|---|---|
| `--eos-ids ID,ID,...` | GGUF eos/eot/eom | tokens that end a reply; also accepts `@FILE` |
| `--temperature F --top-k N --top-p F --min-p F --seed N` | greedy | sampling for `--tokens` (the server handles chat sampling itself) |
| `--images FILE` / `--image-pad ID` | none | pictures as written by `strata-vision`; token marking picture positions |
| `--dump-layers` | off | print a checksum of every layer's stages to stderr |
| `--top-probs N` / `--follow ID,...` | off / none | print N most likely ids per step; write these tokens instead of the picked ones |

**Quality-moving opt-ins (off for strict FP16)**

| Flag | Default | What it does |
|---|---|---|
| `--tail-skip N` | 0 | leave out an off-VRAM expert ranked N+1 or later by every token in a window; faster, answers move |
| `--defer-rank N` | -1 | Expert Deferral: CPU-missed expert of min rank ≥ N computed async while the card runs the next layer |
| `--route-top N` | 0 | leave out a token's experts from place N+1 on, where the host routes |
| `--skip-weight F` | 0 | leave out an off-VRAM expert every token weighs under F of its experts' weight |
| `--cache-bias F` | 0 | add F per expert already in VRAM to router scores; fewer CPU experts, answers move |
| `--attn-requant TYPE`, `--loop-bf16`, `--loopcd-hidden F`, `--loop-adapter PATH`, `--loop-passes/depth N`, `--loopcd-ref MODE`, `--prompt-int8` | — | Inkling 2 / Qwen4 LoopCD / int8 prompt kernel opt-ins — other models |

**Engine environment variables** (set with `-e`, read by the engine itself)

| Name | What it does |
|---|---|
| `STRATA_FREEZE_EXPERTS=1` | hold the CPU/GPU expert split still — same request, same greedy answer bit for bit |
| `STRATA_ROUTE_TAIL_SKIP=N` / `STRATA_DEFER_RANK=N` | env overrides for `--tail-skip` / `--defer-rank` |
| `STRATA_POLY_STAGE_RING=1` / `STRATA_POLY_STAGE_NEXT=1` / `STRATA_BATCH_MTP=1` / `STRATA_POLY_PIN_WORKERS` | env aliases for the matching flags |
| `STRATA_PF_I8MMA=0` | disable the int8 prompt kernel everywhere |

### `setup.py` flag catalogue (what `EXTRA_SETUP_FLAGS` may carry)

| Flag | What it does |
|---|---|
| `--family F`, `--model M` | model family / quant (this build: `qwen4`) |
| `--context N` | max context tokens (env `CONTEXT`) |
| `--rope-scaling {none,linear,yarn}` / `--rope-scale F` | RoPE extension past 262144; scaled context picks `yarn`, factor defaults to final context / 262144 |
| `--kv {int8,q4_0,k8v4,fp16,q8_0,int8k,fp8}` | KV precision above 8K (env `KV`) |
| `--vision {yes,no,none,gpu,cpu}` / `--vision-tokens N` | images: best for the card / none / GPU reader / CPU reader; max image tokens per picture |
| `--experimental-speed-projection on\|off\|GGUF` | experimental control vector on layers 4–44 |
| `--port P`, `--host H`, `--api-key K` | server bind/auth (envs `PORT`, `HOST`, `API_KEY`) |
| `--gpu GPU`, `--gpus GPUS`, `--gpu-roles LIST`, `--layer-split S`, `--no-remote-expert-opt` | multi-GPU placement |
| `--no-browser` / `--browser` | do not / do open the Monitor page when ready |
| `--data-dir DIR`, `--move-data`, `--set-default-data-dir`, `--models-dir DIR` | where model/GGUF files go (env `DATA_DIR`) |
| `--feed URL\|DIR`, `--source {auto,modelscope,huggingface}` | signed update feed; model file source |
| `--gguf-dir DIR`, `--custom-gguf PATH` | use existing GGUF files instead of downloading |
| `--yes`, `--setup`, `--no-start`, `--output {human,jsonl}` | accept recommendations; change settings; install only; machine-readable events |
| `--update`, `--rollback-engine`, `--build`, `--max-compatibility`, `--cuda {12,13,auto}`, `--prebuilt P` | engine management: update, restore, compile, CUDA toolkit, prebuilt source |
| `--prepare-pack DIR`, `--inspect SOURCE [VARIANT ...]`, `--check`, `--calibrate` | build pack only; inspect GGUF headers; check this PC; tune settings (15–30 min) |
| `--draft-vocab {cjk,en,cyrillic,fr,latin,arabic}` | draft layer's token subset |
| `--low-ram {auto,on,off,resident,mmap}`, `--resident-budget-gib N` | read experts from file when RAM is small; GiB of experts kept in RAM |
| `--vram-reserve-mib N` | VRAM left free for other programs; expert cache takes less |
| `--mtp {on,off}`, `--no-draft`, `--drafter {mtp,dflash2,dfly2}` | MTP draft layer; start without the draft block; which drafter (envs `MTP`) |
| `--parallel N` | up to N requests decode together; each slot takes VRAM from the expert cache (env `PARALLEL`) |
| `--warm-start [FILE]`, `--replicas N`, `--replica-profile` | keep an agent system prompt ready; N engines on N GPU groups |
| `--kv-streaming {auto,on,off}` | from 64K: keep KV in RAM, only the attention window in VRAM |
| `--basinkv` + `--basinkv-*` | opt-in BasinKV sparse KV offload (see engine table) |
| `--inkling-small-card {on,off}`, `--backend {cuda,hip,sycl}` | Inkling 2 small-card mode; force backend |

### Safe baseline for a 12 GB card / 51 GiB RAM (Qwen4-35B-A3B)

**BasinKV sparse — current choice (near-constant decode at long context):**

```ini
CONTEXT=256000
KV=fp16                # ignored: --basinkv manages its own FP16 hot slab + quantized host tier
MTP=on
VISION=no
PARALLEL=1             # required: BasinKV is single-sequence (--batch 0)
KV_RESIDENT=           # empty: BasinKV supersedes --kv-resident
API_MONITOR=on
EXTRA_SETUP_FLAGS=--basinkv --basinkv-kv-quant int8 --basinkv-index quest
EXTRA_USER_ARGS=--conversation-cache-mib 0 --vram-pool --stage-ring 1 --stage-next 1 --prompt-batch 512
```

`--basinkv` keeps a fixed ~2048-token FP16 hot slab in VRAM (84–204 MiB at 256K) and stores the full
history in pinned RAM quantized to int8 (`--basinkv-kv-quant`; `wht_int4` is ~2× smaller), with a Quest
INT8 block index prefetching the top-scoring cold blocks — decode stays near-constant and VRAM KV is
fixed, but attention past the hot slab is **approximate** (NIAH 100% in upstream tests to 256K). Setup
omits `--kv` and supersedes `--kv-resident` when `--basinkv` is on. `--conversation-cache-mib 0` frees
RAM; the staging flags speed up prompt reads (orthogonal to the KV mode).

**Exact alternative — every token attended, linear decode slowdown as context grows:**
`CONTEXT=400000`, `KV=fp16`, `KV_RESIDENT=32768`, no `--basinkv`,
`EXTRA_SETUP_FLAGS=--vram-reserve-mib 1536 --kv-streaming on`,
`EXTRA_USER_ARGS=--conversation-cache-mib 0 --stage-read-mib 512 --vram-pool --stage-ring 1 --stage-next 1 --prompt-batch 512`.
`--vram-reserve-mib` leaves room for attention growth and prompt buffers; `--stage-read-mib 512`
addresses the 562 MiB prompt-buffer shortfall at 400K.

Verify after a start:

```sh
docker exec polystrata sh -c 'tr "\0" "\n" < /proc/1/environ | grep -E "EXTRA_SETUP_FLAGS|EXTRA_USER_ARGS"'
docker exec polystrata sh -c 'cat /opt/polystrata/terminal/strata-*.json'   # user_args holds the injected flags
```

## Multiple models, lazy loading and on-demand switching

The entrypoint detects **every model folder** under `GGUF_DIR` (every direct subdirectory
holding a `*-00001-of-*.gguf`), runs the setup for each one that has no config yet, and
writes `"lazy_load": true` and `"switch_on_request": true` into the served config. The
server then starts with nothing in memory; the first generation request — naming whichever
installed model it likes in `"model"` — loads that model, and `GET /v1/models` lists all
of them. Only one model is ever in memory: switching restarts the engine (~8–16 s with
files in page cache). `KV_RESIDENT`/`API_MONITOR`/`EXTRA_USER_ARGS`, `ANSWER_ROOM` and the loop-guard envs
(`REASONING_LOOP_RECOVERY`/`REPEAT_STOP_TOKENS`/`REASONING_BUDGET_TOKENS`) are applied to **every**
config, because a switch runs the newly loaded model's own config.

`LAZY_LOAD=off` restores the old behaviour (the default model loads at start; switching
still works). `MODEL_DEFAULT` picks which config is served when several are mounted —
its config file name, stem, `model_name` or `display_name`, exactly (case aside); empty
means the newest config, as before.

The first model's setup prints the whole init (banner, PC check, packages, engine); later
models print only their own section, so the instructions do not repeat once per model
folder.

## One folder for every log (`LOG_DIR`)

The engine writes each model's log to the path stored in that model's `strata-*.json`
(`"log"`) — by default `strata-<model>.log` next to the config, inside the container
filesystem, gone on recreate. Set `LOG_DIR=/logs`: the entrypoint creates the folder and
rewrites every config's `"log"` into it (re-applied after each recreate, when setup.py
regenerates the configs), so one bind mount holds every model's log — including one added
later:

```yaml
environment:
  LOG_DIR: /logs
volumes:
  - ./polystrata-logs:/logs        # host path overridable via POLYSTRATA_LOGS
```

This repository's `compose.yaml` does exactly this. It needs this repository's
`docker-entrypoint.sh` (compose bind-mounts it); an older image's baked-in entrypoint
ignores `LOG_DIR` and keeps the logs inside the container.

## Where these are already set

- `compose.yaml`: `ulimits.memlock`, `shm_size: 2gb`, `stop_grace_period: 2m` — use compose and you
  never type the flags.
- The README's `docker run` example carries all three.
