#!/bin/sh
# First start: prepare a pack for the model in GGUF_DIR (or MODEL_DIR), then serve.
# Later starts (same container): the config already exists, the server starts directly.
# Recreated container: setup.py reruns but the engine and /data packs are already there — it only rewrites configs.
#
# Environment (all optional; see .env.example):
#   GGUF_DIR     the model's folder containing both -00001/-00002 shards    (default /models)
#                or a root of per-model folders (legacy multi-model, opt in with SINGLE_MODEL=off).
#   MODEL_DIR    alternative name for GGUF_DIR; if set, overrides GGUF_DIR.  (default: empty)
#   CONTEXT      max context tokens                                           (default 131072)
#   KV           fp16 | q8_0 | q4_0                                          (default q8_0)
#   MTP          on | off — use the model's MTP draft layer                  (default off)
#   VISION       yes | no — serve picture inputs                             (default no)
#   PARALLEL     engine batch slots                                           (default: setup's choice)
#   KV_RESIDENT  attention-cache rows kept in VRAM; the rest streams from RAM. Empty = off.
#                                                                                    (default: empty)
#   API_MONITOR  on | off — keep the last 100 requests for /api-monitor.      (default: empty)
#   API_MONITOR_FILE  JSONL path for durable monitor history.                (default: unset)
#   REASONING_LOOP_RECOVERY  stop | recover | wrap | off                      (default: empty)
#   REPEAT_STOP_TOKENS  whole number >= 0 — end reply when one token repeats this many times in a row.
#                                                                                    (default: empty)
#   REASONING_BUDGET_TOKENS  cap thinking at N tokens, then answer.           (default: empty)
#   ANSWER_ROOM  true | false — server's answer room                          (default: empty = on)
#   DECENSOR     auto | off | /path/to/map.gguf                               (default: empty)
#   DECENSOR_STRENGTH  projection strength when DECENSOR is set               (default: 1.0)
#   DECENSOR_CACHE_DIR  cache folder for auto-extracted maps                  (default: /data/decensor)
#   PORT         server port                                                  (default 8080)
#   HOST         listen address                                               (default 0.0.0.0)
#   API_KEY      key clients must present                                     (default: empty)
#   DATA_DIR     where the prepared pack lives                                (default /data/models)
#   LOG_DIR      engine log folder inside the container                       (default: empty)
#   EXTRA_SETUP_FLAGS  space-separated setup.py flags appended after first-start setup.
#                                                                                    (default: empty)
#   EXTRA_USER_ARGS    space-separated engine flags written into user_args; deduped on recreate.
#                                                                                    (default: empty)
#   SINGLE_MODEL on | off — single-model mode (one folder, no scanning). On by default.
#                Off = legacy multi-model mode (scan sub-folders under GGUF_DIR).
#                                                                                    (default: on)
#   LAZY_LOAD    on | off — write lazy_load + switch_on_request into config.  (default: off)
set -eu

ROOT=/opt/polystrata
GGUF_DIR=${GGUF_DIR:-/models}
MODEL_DIR=${MODEL_DIR:-$GGUF_DIR}
CONTEXT=${CONTEXT:-131072}
KV=${KV:-q8_0}
MTP=${MTP:-off}
VISION=${VISION:-no}
PORT=${PORT:-8080}
HOST=${HOST:-0.0.0.0}
API_KEY=${API_KEY:-}
KV_RESIDENT=${KV_RESIDENT:-}
API_MONITOR=${API_MONITOR:-}
REASONING_LOOP_RECOVERY=${REASONING_LOOP_RECOVERY:-}
REPEAT_STOP_TOKENS=${REPEAT_STOP_TOKENS:-}
REASONING_BUDGET_TOKENS=${REASONING_BUDGET_TOKENS:-}
ANSWER_ROOM=${ANSWER_ROOM:-}
DECENSOR=${DECENSOR:-}
DECENSOR_STRENGTH=${DECENSOR_STRENGTH:-}
DECENSOR_CACHE_DIR=${DECENSOR_CACHE_DIR:-}
DATA_DIR=${DATA_DIR:-/data/models}
LOG_DIR=${LOG_DIR:-}
EXTRA_SETUP_FLAGS=${EXTRA_SETUP_FLAGS:-}
EXTRA_USER_ARGS=${EXTRA_USER_ARGS:-}
SINGLE_MODEL=${SINGLE_MODEL:-on}
case $(printf '%s' "$SINGLE_MODEL" | tr 'A-Z' 'a-z') in
  on|true|1|yes)   SINGLE_MODEL=true ;;
  off|false|0|no)  SINGLE_MODEL=false ;;
  *) echo "polystrata: SINGLE_MODEL must be on or off, not '$SINGLE_MODEL'" >&2; exit 1 ;;
esac
LAZY_LOAD=${LAZY_LOAD:-off}
case $(printf '%s' "$LAZY_LOAD" | tr 'A-Z' 'a-z') in
  on|true|1|yes)  LAZY_LOAD=true ;;
  off|false|0|no) LAZY_LOAD=false ;;
  *) echo "polystrata: LAZY_LOAD must be on or off, not '$LAZY_LOAD'" >&2; exit 1 ;;
esac

# Validate EXTRA_SETUP_FLAGS against the installed setup.py --help at start.
SETUP_FLAG_ALLOWLIST="--family --model --context --rope-scaling --rope-scale --kv --vision --vision-tokens \
--experimental-speed-projection --port --gpu --gpus --gpu-roles --layer-split --no-remote-expert-opt \
--host --api-key --no-browser --browser --data-dir --move-data --set-default-data-dir --models-dir \
--feed --gguf-dir --yes --setup --no-start --output --update --rollback-engine --build \
--max-compatibility --source --prepare-pack --inspect --custom-gguf --cuda --prebuilt --check \
--calibrate --draft-vocab --low-ram --resident-budget-gib --vram-reserve-mib --mtp --no-draft \
--drafter --parallel --warm-start --replicas --replica-profile --kv-streaming --basinkv \
--basinkv-resident --basinkv-cap --basinkv-index --basinkv-kv-quant --basinkv-alpha --basinkv-beta \
--inkling-small-card --backend --attn-requant --loop-bf16 --remote-expert-opt --tail-skip"

# ---------------------------------------------------------------------------
# Single-model mode (default): the model IS $MODEL_DIR.  One folder, one config.
# Legacy multi-model mode: scan sub-folders under $GGUF_DIR for tiers.
# ---------------------------------------------------------------------------
if [ "$SINGLE_MODEL" = "true" ]; then
  # Direct single folder — resolve to a path containing *.gguf files.
  if [ -d "$MODEL_DIR" ] && find "$MODEL_DIR" -maxdepth 1 -name "*-00001-of-*.gguf" 2>/dev/null | grep -q .; then
    TIER="$MODEL_DIR"
  elif [ -d "$MODEL_DIR" ] && find "$MODEL_DIR" -maxdepth 1 -name "*.gguf" 2>/dev/null | grep -q .; then
    # Single-file model (no split shards).
    TIER="$MODEL_DIR"
  else
    echo "polystrata: no GGUF files in $MODEL_DIR" >&2
    echo "  Mount the model's folder (BOTH shards, -00001 and -00002) there. E.g.:" >&2
    echo "    -v /path/to/Qwen4-35B-A3B-UD-Q4_K_XL:/models:ro" >&2
    exit 1
  fi
  TIERS="$TIER"
else
  # Legacy multi-model detection (kept for backwards compat).
  if [ ! -d "$GGUF_DIR" ]; then
    echo "polystrata: $GGUF_DIR not found (multi-model mode needs a directory)" >&2; exit 1
  fi
  TIERS=$(find "$GGUF_DIR" -mindepth 2 -maxdepth 2 -name "*-00001-of-*.gguf" 2>/dev/null |
          sed 's|/[^/]*$||' | sort -u || true)
  if [ -z "$TIERS" ] && find "$GGUF_DIR" -maxdepth 1 -name "*-00001-of-*.gguf" 2>/dev/null | grep -q .; then
    TIERS="$GGUF_DIR"
  fi
  if [ -z "$TIERS" ]; then
    SHARD=$(find "$GGUF_DIR" -maxdepth 2 -name "*.gguf" 2>/dev/null | sort | head -1 || true)
    [ -n "$SHARD" ] && TIERS=$(dirname "$SHARD")
  fi
  if [ -z "$TIERS" ]; then
    echo "polystrata: no .gguf files under $GGUF_DIR" >&2; exit 1
  fi
fi

echo "polystrata: model folder(s):"
for t in $TIERS; do echo "  - $t"; done

cd "$ROOT/terminal"

# Validate EXTRA_SETUP_FLAGS once, against the installed setup.py itself.
EXTRA_SETUP_EXTRA=""
if [ -n "$EXTRA_SETUP_FLAGS" ]; then
  derived=$(.venv/bin/python setup.py --help 2>&1 | grep -oE -- '--[A-Za-z][A-Za-z0-9-]*' | sort -u | tr '\n' ' ')
  if [ -z "$derived" ]; then
    echo "polystrata: warning: setup.py --help unreadable — falling back to the baked-in flag list" >&2
    derived="$SETUP_FLAG_ALLOWLIST"
  fi
  set -f
  for tok in $EXTRA_SETUP_FLAGS; do
    case "$tok" in
      --*)
        case " $derived " in
          *" $tok "*) ;;
          *) echo "polystrata: EXTRA_SETUP_FLAGS: unknown setup.py flag '$tok'" >&2; exit 1 ;;
        esac
        ;;
      *)
        bad=$(printf '%s' "$tok" | tr -d 'A-Za-z0-9_.:=/@,+-')
        if [ -n "$bad" ]; then
          echo "polystrata: EXTRA_SETUP_FLAGS: illegal characters in '$tok'" >&2; exit 1
        fi
        ;;
    esac
  done
  set +f
  echo "polystrata: extra setup flags: $EXTRA_SETUP_FLAGS"
  EXTRA_SETUP_EXTRA=1
fi

# Setup: one pass for the detected model(s). Skip if a config already references it.
INIT_SHOWN=0
for tier in $TIERS; do
  FIRST_SHARD=$(find "$tier" -maxdepth 1 -name "*-00001-of-*.gguf" 2>/dev/null | sort | head -1 || true)
  if [ -z "$FIRST_SHARD" ]; then
    echo "polystrata: warning: $tier has no -00001-of-*.gguf shard, skipping" >&2; continue
  fi
  BASE=$(basename "$FIRST_SHARD")
  if ls strata-*.json >/dev/null 2>&1 && grep -lF -- "$BASE" strata-*.json >/dev/null 2>&1; then
    echo "polystrata: $tier is already configured"; continue
  fi
  echo "polystrata: preparing the pack for $tier"
  mkdir -p "$DATA_DIR"
  set -- --yes --custom-gguf "$tier" \
         --context "$CONTEXT" --kv "$KV" --mtp "$MTP" --vision "$VISION" \
         --port "$PORT" --host "$HOST" --data-dir "$DATA_DIR" --no-start
  [ -n "${PARALLEL:-}" ] && set -- "$@" --parallel "$PARALLEL"
  [ -n "$API_KEY" ] && set -- "$@" --api-key "$API_KEY"
  if [ -n "$EXTRA_SETUP_EXTRA" ]; then
    set -f; set -- "$@" $EXTRA_SETUP_FLAGS; set +f
  fi
  ( cd "$ROOT" && ./setup.sh "$@" )
  INIT_SHOWN=1
done

# LOG_DIR: point every config's engine log at one folder.
if [ -n "$LOG_DIR" ]; then
  mkdir -p "$LOG_DIR"
  LOG_DIR="$LOG_DIR" .venv/bin/python - <<'PYEOF'
import glob, json, os
log_dir = os.path.abspath(os.environ["LOG_DIR"])
changed = 0
for path in sorted(glob.glob("strata-*.json")):
    with open(path, encoding="utf-8") as f: cfg = json.load(f)
    old = str(cfg.get("log") or "")
    name = os.path.basename(old) if old else os.path.splitext(os.path.basename(path))[0] + ".log"
    new = os.path.join(log_dir, name)
    if old != new:
        cfg["log"] = new
        with open(path, "w", encoding="utf-8") as f: json.dump(cfg, f, indent=1)
        changed += 1; print("polystrata: %s log -> %s" % (path, new))
if changed: print("polystrata: %d config(s) write their log to %s" % (changed, log_dir))
PYEOF
fi

# Apply env vars to configs.
if [ -n "$KV_RESIDENT" ] || [ -n "$EXTRA_USER_ARGS" ] || [ -n "$API_MONITOR" ] || \
   [ -n "$REASONING_LOOP_RECOVERY" ] || [ -n "$REPEAT_STOP_TOKENS" ] || [ -n "$REASONING_BUDGET_TOKENS" ] || \
   [ -n "$ANSWER_ROOM" ] || [ -n "$DECENSOR" ] || [ -n "$DECENSOR_STRENGTH" ] || [ -n "$DECENSOR_CACHE_DIR" ]; then
  KV_RESIDENT="$KV_RESIDENT" EXTRA_USER_ARGS="$EXTRA_USER_ARGS" API_MONITOR="$API_MONITOR" \
  REASONING_LOOP_RECOVERY="$REASONING_LOOP_RECOVERY" REPEAT_STOP_TOKENS="$REPEAT_STOP_TOKENS" \
  REASONING_BUDGET_TOKENS="$REASONING_BUDGET_TOKENS" ANSWER_ROOM="$ANSWER_ROOM" \
  DECENSOR="$DECENSOR" DECENSOR_STRENGTH="$DECENSOR_STRENGTH" DECENSOR_CACHE_DIR="$DECENSOR_CACHE_DIR" \
  .venv/bin/python - <<'PYEOF'
import fnmatch, glob, json, os, re, subprocess, sys

paths = sorted(glob.glob("strata-*.json"))
kv = os.environ.get("KV_RESIDENT", "")
raw = os.environ.get("EXTRA_USER_ARGS", "")
monitor = os.environ.get("API_MONITOR", "").strip().lower()
if monitor and monitor not in ("on","true","1","yes","off","false","0","no"):
    sys.exit("polystrata: API_MONITOR must be on or off, not '%s'" % os.environ["API_MONITOR"])
monitor = {"on":True,"true":True,"1":True,"yes":True}.get(monitor) if monitor else None

loop_raw = os.environ.get("REASONING_LOOP_RECOVERY","").strip().lower()
if loop_raw not in ("","stop","recover","wrap","off","true","on","yes"):
    sys.exit("polystrata: REASONING_LOOP_RECOVERY must be stop, recover, wrap or off")
loop_rec = {"":None,"off":False,"true":"recover","on":"recover","yes":"recover"}.get(loop_raw, loop_raw)

def _int_env(name):
    raw = os.environ.get(name,"").strip()
    if not raw: return None
    if not raw.isdigit(): sys.exit("polystrata: %s must be a whole number >= 0" % name)
    return int(raw)

repeat_stop = _int_env("REPEAT_STOP_TOKENS")
reasoning_budget = _int_env("REASONING_BUDGET_TOKENS")

# Derive allowed user_args from strata-poly --help.
allow_file = None
try:
    allow_txt = subprocess.run(["strata-poly","--help"], capture_output=True, text=True).stdout + \
                subprocess.run(["strata-poly","--help"], capture_output=True, text=True).stderr
    allowed = set(re.findall(r'--[A-Za-z][A-Za-z0-9_-]*', allow_txt))
except: allowed = set()

SAFE = re.compile(r'^[A-Za-z0-9_.:=/@,\+\-]+$')

def drop(lst, tok): return [x for x in lst if not fnmatch.fnmatch(x, tok)]

for path in paths:
    with open(path) as f: cfg = json.load(f)
    ua = list(cfg.get("user_args") or [])
    if kv and "--kv-resident" in allowed:
        ua = drop(ua,"--kv-resident") + ["--kv-resident",kv]
    # merge EXTRA_USER_ARGS (deduped)
    i = 0; toks = raw.split()
    while i < len(toks):
        tok = toks[i]; val = None
        if i+1 < len(toks) and not toks[i+1].startswith("--"): val = toks[i+1]
        ua = drop(ua,tok); ua.append(tok)
        if val is not None: ua.append(val)
        i += 1
    cfg["user_args"] = ua

    # Loop guards.
    guards=[]
    if loop_rec is not False and "reasoning_loop_recovery" in allowed or loop_rec is False:
        cfg["reasoning_loop_recovery"] = loop_rec; guards.append("recovery=%s"%loop_rec)
    elif loop_rec is not None:
        cfg["reasoning_loop_recovery"] = loop_rec; guards.append("recovery=%s"%loop_rec)
    if repeat_stop is not None: cfg["repeat_stop_tokens"]=repeat_stop; guards.append("stop=%d"%repeat_stop)
    if reasoning_budget is not None: cfg["reasoning_budget_tokens"]=reasoning_budget; guards.append("budget=%d"%reasoning_budget)
    if guards: print("polystrata: %s loop guards: %s"%(path," ".join(guards)))

    ar = os.environ.get("ANSWER_ROOM","").strip().lower()
    if ar in ("true","on","1","yes"): cfg["answer_room"]=True; print("polystrata: %s answer_room: on"%path)
    elif ar in ("false","off","0","no"): cfg["answer_room"]=False; print("polystrata: %s answer_room: off"%path)

    dc = os.environ.get("DECENSOR","").strip()
    if dc.lower()=="off": cfg["decensor"]=False
    elif dc and dc.lower()!="auto": cfg["decensor"]=dc; dc_strength=os.environ.get("DECENSOR_STRENGTH","1.0")
        try: cfg["decensor_strength"]=float(dc_strength)
        except: pass
    elif dc.lower()=="auto":
        cfg["decensor"]={"enabled":True,"cache_dir":os.environ.get("DECENSOR_CACHE_DIR","/data/decensor")}
    if "decensor" in cfg: print("polystrata: %s decensor: %r"%(path,cfg.get("decensor")))

    with open(path,"w") as f: json.dump(cfg, f, indent=1)
PYEOF
fi

# Pick the config to serve. In single-model mode there's exactly one — just use it.
if [ "$SINGLE_MODEL" = "true" ]; then
  CFG=$(ls strata-*.json 2>/dev/null | head -1 || true)
else
  # Legacy multi-model: pick by MODEL_DEFAULT or newest.
  CFG=$(ls -t strata-*.json 2>/dev/null | head -1 || true)
fi

if [ -z "$CFG" ]; then
  echo "polystrata: setup wrote no config (strata-*.json)" >&2; exit 1
fi

# Lazy load / switch_on_request.
if [ "$LAZY_LOAD" = "true" ]; then
  LAZY_LOAD=true .venv/bin/python - <<'PYEOF'
import json, os
path = os.popen("ls strata-*.json | head -1").read().strip()
with open(path) as f: cfg=json.load(f)
cfg["lazy_load"]=True; cfg["switch_on_request"]=True
with open(path,"w") as f: json.dump(cfg, f, indent=1)
print("polystrata: lazy_load -> %s"%path, file=__import__('sys').stderr)
PYEOF
fi

echo "polystrata: serving $CFG on ${HOST}:${PORT}"
exec .venv/bin/python serve/server.py --engine strata --config "$CFG" --port "$PORT"
