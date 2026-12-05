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

## Where these are already set

- `compose.yaml`: `ulimits.memlock`, `shm_size: 2gb`, `stop_grace_period: 2m` — use compose and you
  never type the flags.
- The README's `docker run` example carries all three.
