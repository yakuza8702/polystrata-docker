# syntax=docker/dockerfile:1
#
# PolyStrata container image — the FAST strata-poly engine, with nothing compiled.
#
#   polystrata/   the simplexai-labs/PolyStrata checkout at the same release tag the engine
#                 comes from (setup.py, terminal/ = the Python server, tools/)
#   engine/       strata-poly + strata-vision + BUILD.json, extracted from the upstream
#                 release tarball strata-poly-linux-x64-cuda13-*.tar.gz
#
# Both folders are assembled by .github/workflows/build-image.yml into this build context;
# to build by hand, put them next to this Dockerfile (see the README).
#
# The engine's BUILD.json matches the checkout's source hash, so the first container start
# KEEPS this engine instead of downloading or compiling anything.
#
# Run (host needs the NVIDIA driver 580+ and the NVIDIA Container Toolkit):
#   docker run -d --gpus all -p 127.0.0.1:8080:8080 \
#     --ulimit memlock=-1:-1 --shm-size 2g --stop-timeout 120 \
#     -v polystrata-data:/data -v /path/to/UD-Q6_K_XL:/models:ro \
#     -e API_KEY=$(openssl rand -hex 24) \
#     ghcr.io/yakuza8702/polystrata-docker:latest

ARG BASE_IMAGE=nvidia/cuda:13.0.3-runtime-ubuntu24.04
FROM ${BASE_IMAGE}

# The engine binary needs libcublas.so.13 and libcudart.so.13 (this base image carries them)
# and libcuda.so.1 (the host's NVIDIA driver, passed through by the container toolkit).
ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONUNBUFFERED=1 \
    LANG=C.UTF-8 \
    POLYSTRATA_HOME=/opt/polystrata

RUN apt-get update && apt-get install -y --no-install-recommends \
        python3 python3-venv python3-pip curl ca-certificates \
        libgomp1 libatomic1 \
    && rm -rf /var/lib/apt/lists/*

# PolyStrata sources at the release tag: setup.py at the root, the Terminal (Python server) in terminal/.
COPY polystrata/ ${POLYSTRATA_HOME}/

# The ready-made engine, exactly where setup.py looks for it: terminal/engine-poly/.
COPY engine/ ${POLYSTRATA_HOME}/terminal/engine-poly/
RUN chmod +x ${POLYSTRATA_HOME}/terminal/engine-poly/strata-poly \
             ${POLYSTRATA_HOME}/terminal/engine-poly/strata-vision

# The Terminal's Python environment, built here so the first container start installs nothing.
# setup.sh reuses an existing .venv — it only creates one when it is missing.
RUN python3 -m venv ${POLYSTRATA_HOME}/terminal/.venv \
    && ${POLYSTRATA_HOME}/terminal/.venv/bin/python -m pip install --no-cache-dir --upgrade pip \
    && ${POLYSTRATA_HOME}/terminal/.venv/bin/python -m pip install --no-cache-dir \
         -r ${POLYSTRATA_HOME}/terminal/requirements.txt

COPY docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
RUN chmod +x /usr/local/bin/docker-entrypoint.sh

# /data holds the prepared pack (expert profile, tokenizer), the MTP layer and any downloads;
# the engine and the Terminal are part of the image, so nothing else is written outside /data
# except the config setup.py generates inside the container layer.
VOLUME ["/data"]
EXPOSE 8080

# /health answers once the server is up. The port only opens after the model is loaded
# (minutes for a big Qwen4 pack on first start), so the start period is generous: a too short
# one marks a still-preparing container unhealthy and a restart policy kills it mid-work.
HEALTHCHECK --interval=30s --timeout=5s --start-period=900s --retries=5 \
  CMD curl -fs "http://127.0.0.1:${PORT:-8080}/health" || exit 1

ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
