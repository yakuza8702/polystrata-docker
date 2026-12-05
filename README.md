# strata-docker — Strata container images built on GitHub Actions

Strata ([Niko1221/Strata](https://github.com/Niko1221/Strata)) with **Qwen4-35B-A3B** support, built as a
container image **on GitHub's runners** — nothing is compiled on your own PC. Run the workflow by hand,
it grabs the upstream repository (the newest release by default), builds the image, and pushes it to
`ghcr.io/<you>/strata` tagged with the upstream version **and** with `latest-*`, so you can always tell
which build you are running.

```
ghcr.io/yakuza8702/strata:0.2.27-cuda13     <- the upstream version
ghcr.io/yakuza8702/strata:latest-cuda13     <- always the newest build
ghcr.io/yakuza8702/strata:latest            <- release builds only
```

## Run it

**Actions → Build Strata image → Run workflow.** Nothing else to configure; the defaults are set for an
RTX 3060 (12 GB) on driver 580+ with Qwen4-35B-A3B.

| Input | Default | What it does |
|---|---|---|
| `upstream_ref` | *(empty)* | Empty = the newest `Niko1221/Strata` release. You can pin `v0.2.27`, or use `main` / a commit sha for an unreleased build. |
| `build_mode` | `source` | `source` compiles the CUDA engine inside the image (`tools/docker/Dockerfile.src`), ~30–60 min. `ready` skips the compile and assembles the image from the release's prebuilt engine packages, ~10 min (needs a release tag). |
| `cuda_variant` | `cuda13` | `cuda13` = driver 580+ (RTX 20–50). `cuda12` = driver 575–579 (GTX 10 / P100 / V100). |
| `cuda_architectures` | `86` | The only thing that really controls build time: one arch (`86` = RTX 3060) instead of upstream's `75;80;86;89;120`. `89` = RTX 40, `120` = RTX 50. |
| `build_vision` / `build_hy4` / `build_inkling` | off | Extra engines. Off = a much shorter build. Turn them on if you need the picture reader or those shapes. |
| `push` | on | Off = build only, nothing is published (a dry run). |
| `move_latest` | on | Also moves `latest-cuda13` (and `latest` for a release build). |
| `force` | off | Rebuild even when that exact version tag already exists in ghcr.io (otherwise the run is skipped — a second run of the same version costs nothing). |
| `runner` | `ubuntu-24.04` | 4 core / 16 GB / ~14 GB disk. If the source build runs out of disk, re-run with `ubuntu-latest-8core` or `-16core`. |

Build-time reduction, in the order that matters:

1. **One CUDA architecture** (`86`) instead of five — the engine is compiled once, not five times.
2. **`BUILD_HY4=0` / `BUILD_INKLING=0`** — two extra engine binaries are not compiled at all.
3. **GitHub Actions layer cache** (`type=gha`, `mode=max`) — the base image, the apt layer and the pip
   layer are reused between runs; only the compile is redone for a new upstream version.
4. **Skip when the tag already exists** — re-running the workflow for an already-built version is free.

> The cache is per branch: it only helps for runs on the branch that created it (normally `main`).

## Use the image on your server

```sh
cd /opt/strata-docker          # or clone this repository there
cp .env.example .env
sed -i "s/^API_KEY=.*/API_KEY=$(openssl rand -hex 24)/" .env
docker compose up -d
docker compose logs -f         # first start downloads the model, then prepares the pack
```

`docker ps` shows `healthy` when the model is loaded. Then:

```sh
docker exec strata strata monitor --once
docker exec strata strata launch --show-key --preset docker
curl -H "Authorization: Bearer $(grep API_KEY .env | cut -d= -f2)" http://127.0.0.1:8080/v1/models
```

Host requirements: NVIDIA driver **580+** for the `cuda13` image, NVIDIA Container Toolkit installed,
and ~30 GB of disk for the model. The model, the prepared pack and the API key live in the `strata-data`
volume, so rebuilding or updating the image never downloads them again.

### Which Qwen4 pack on a 12 GB card

| `MODEL=` | Size | Notes |
|---|---|---|
| `Compact` | ~11.5 GB | Strata's own Q4 `.strata` build. The recommended Q4 for a 12 GB card and the fastest here (~55–66 tok/s on a 3060, more with the MTP drafter). |
| `UD-IQ4_XS` | ~20.5 GB | Unsloth Q4 GGUF, middle ground. |
| `UD-Q4_K_XL` | ~24.7 GB + ~11.5 GB PLE | Best quality; Strata suggests ~64 GB RAM, with 32 GB the excess streams from SSD. |
| `UD-IQ3_XXS` | smallest | Q3, lowest disk/RAM need. |

Strata's quality yardstick against Q8_0: `UD-Q4_K_XL` 97.7% top-1 agreement (KL 0.015), `UD-IQ3_XXS`
96.4% (KL 0.034).

## First push: make the package public

The first run creates `ghcr.io/<you>/strata` as a **private** package. Either log in on your server:

```sh
docker login ghcr.io -u <you>            # a classic PAT with read:packages is enough
```

or make it public once — **github.com → your packages → strata → Package settings → Change visibility → Public** —
then `docker pull ghcr.io/yakuza8702/strata:latest-cuda13` works without a login.

## Why build your own image

Upstream publishes images too (`ghcr.io/niko1221/strata:0.2.27-cuda13`), but they lag behind: their
workflow is started by hand per release, and the tags for some versions are missing or built from older
engine packages. This repository rebuilds from upstream source on demand, pinned to one GPU
architecture, and you control the tags. If you only ever want the newest release with no tuning, the
upstream image is the shorter path.

## Troubleshooting

| Symptom | Fix |
|---|---|
| The run is skipped instantly | That version tag already exists in ghcr.io. Re-run with `force=true`. |
| `no space left on device` during the compile | Re-run with a larger runner (`ubuntu-latest-8core`), and keep `build_vision`/`build_hy4`/`build_inkling` off. |
| The build takes over an hour | `cuda_architectures` is not narrowed to your card, or an extra engine is on. |
| `ready mode needs a release tag` | `ready` uses the release's engine packages — give a tag such as `v0.2.27`, or use `source`. |
| `docker pull` says *not found* / *denied* | The package is still private: see "First push" above. |
| The container exits at start | `docker logs strata`; the engine's own error is in the container log, not only the server log. |
| Qwen4 not offered by `FAMILY=qwen4-35b-a3b` | The image predates Strata 0.2.26 (Qwen4 support). Rebuild from a newer upstream tag. |
