#!/bin/sh
# First start: prepare the model pack for the GGUFs mounted at /models, then serve.
# Later starts (same container): the config already exists, the server starts directly.
# Recreated container: setup.py reruns, but the engine, the Python env and the /data pack
# are all already there, so it only rewrites the config — no downloads, no compile.
#
# Environment (all optional; see .env.example):
#   GGUF_DIR   folder with the model's GGUF shards, mounted read-only  (default /models)
#   CONTEXT    max context tokens                                      (default 131072)
#   KV         fp16 | q8_0 | q4_0                                      (default q8_0)
#   MTP        on | off — use the model's MTP draft layer              (default off)
#   VISION     yes | no — serve picture inputs                         (default no)
#   PARALLEL   engine batch slots                                      (default: setup's choice)
#   KV_RESIDENT  attention-cache rows kept in VRAM; the rest streams from RAM (long contexts on
#                small cards, e.g. 32768). Setup never adds it for Qwen4, so it goes in as a
#                user_arg; empty = off                                        (default: empty)
#   API_MONITOR  on | off — keep the last 100 requests' prompts and answers in memory for
#                /api-monitor and GET /api/requests. Setup never turns it on, and the config is
#                rewritten from scratch on every container recreate, so the entrypoint writes it
#                back the same way it does KV_RESIDENT; empty = leave setup's choice (off)
#                                                                                    (default: empty)
#   API_MONITOR_FILE  where the monitor ALSO appends each request (JSON Lines) so the history survives a
#                restart; the server reads this itself, the entrypoint does not. Unset or empty with API_MONITOR
#                on = /data/api-monitor.jsonl (the volume), used only when /data exists, so a host run without
#                /data stays in memory. "off" = memory only.                (default: unset)
#   PORT       server port                                             (default 8080)
#   HOST       listen address                                          (default 0.0.0.0)
#   API_KEY    key clients must present                                (default: empty)
#   DATA_DIR   where the prepared pack lives (keep it on a volume)     (default /data/models)
set -eu

ROOT=/opt/polystrata
GGUF_DIR=${GGUF_DIR:-/models}
CONTEXT=${CONTEXT:-131072}
KV=${KV:-q8_0}
MTP=${MTP:-off}
VISION=${VISION:-no}
PORT=${PORT:-8080}
HOST=${HOST:-0.0.0.0}
API_KEY=${API_KEY:-}
KV_RESIDENT=${KV_RESIDENT:-}
API_MONITOR=${API_MONITOR:-}
DATA_DIR=${DATA_DIR:-/data/models}

# Find the model: the first shard of the GGUF folder. The engine reads its siblings
# (the -00002 engram shard, MTP layer) by itself from the same folder.
SHARD=""
if [ -d "$GGUF_DIR" ]; then
  SHARD=$(find "$GGUF_DIR" -maxdepth 2 -name "*-00001-of-*.gguf" 2>/dev/null | sort | head -1 || true)
  [ -n "$SHARD" ] || SHARD=$(find "$GGUF_DIR" -maxdepth 2 -name "*.gguf" 2>/dev/null | sort | head -1 || true)
fi
if [ -z "$SHARD" ]; then
  echo "polystrata: no .gguf files in $GGUF_DIR" >&2
  echo "  Mount the model's folder (BOTH shards, -00001 and -00002) there, e.g.:" >&2
  echo "    -v /path/to/UD-Q6_K_XL:/models:ro" >&2
  exit 1
fi
echo "polystrata: model folder $(dirname "$SHARD") ($(basename "$SHARD") found)"

cd "$ROOT/terminal"
if ! ls strata-*.json >/dev/null 2>&1; then
  echo "polystrata: first start — preparing the pack (engine and Python are already in the image)"
  mkdir -p "$DATA_DIR"
  set -- --yes --custom-gguf "$GGUF_DIR" \
         --context "$CONTEXT" --kv "$KV" --mtp "$MTP" --vision "$VISION" \
         --port "$PORT" --host "$HOST" --data-dir "$DATA_DIR" --no-start
  [ -n "${PARALLEL:-}" ] && set -- "$@" --parallel "$PARALLEL"
  [ -n "$API_KEY" ] && set -- "$@" --api-key "$API_KEY"
  ( cd "$ROOT" && ./setup.sh "$@" )
fi

CFG=$(ls -t strata-*.json 2>/dev/null | head -1)
if [ -z "$CFG" ]; then
  echo "polystrata: setup wrote no config (strata-*.json) — see the log above" >&2
  exit 1
fi
if [ -n "$KV_RESIDENT" ]; then
  echo "polystrata: KV streaming: --kv-resident $KV_RESIDENT (the rest streams from RAM)"
  CFG="$CFG" KV_RESIDENT="$KV_RESIDENT" .venv/bin/python - <<'PYEOF'
import json, os
path = os.environ["CFG"]
with open(path) as f:
    cfg = json.load(f)
ua = list(cfg.get("user_args") or [])
out, i = [], 0
while i < len(ua):                      # drop any stale --kv-resident and its value
    if ua[i] == "--kv-resident":
        i += 2
        continue
    out.append(ua[i])
    i += 1
out += ["--kv-resident", str(os.environ["KV_RESIDENT"])]
cfg["user_args"] = out
with open(path, "w") as f:
    json.dump(cfg, f, indent=1)
PYEOF
fi

# The same reason for api_monitor: setup.py writes the config from scratch on every recreate, so a
# key it does not know about (it has no --api-monitor flag) would be lost with the container.
# Written into the config rather than passed as --api-monitor so that it also shows up in, and can
# be toggled from, PolyStrata's own Settings view (runconfig's EDITABLE list).
if [ -n "$API_MONITOR" ]; then
  MONITOR=$(printf '%s' "$API_MONITOR" | tr 'A-Z' 'a-z')   # ON / True / YES all mean the same
  case "$MONITOR" in
    on|true|1|yes) MONITOR=true ;;
    off|false|0|no) MONITOR=false ;;
    *) echo "polystrata: API_MONITOR must be on or off, not '$API_MONITOR'" >&2; exit 1 ;;
  esac
  echo "polystrata: api_monitor $API_MONITOR (records the last 100 requests' prompts and answers in memory)"
  CFG="$CFG" API_MONITOR="$MONITOR" .venv/bin/python - <<'PYEOF'
import json, os
path = os.environ["CFG"]
with open(path) as f:
    cfg = json.load(f)
# A real JSON boolean: server.py tests `cfg.get("api_monitor") is True`, so the string "true" is not enough.
cfg["api_monitor"] = os.environ["API_MONITOR"] == "true"
with open(path, "w") as f:
    json.dump(cfg, f, indent=1)
PYEOF
fi
echo "polystrata: serving $CFG on ${HOST}:${PORT}"
exec .venv/bin/python serve/server.py --engine strata --config "$CFG" --port "$PORT"
