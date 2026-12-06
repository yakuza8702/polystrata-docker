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
#   EXTRA_SETUP_FLAGS  space-separated setup.py flags, appended to the first-start setup call.
#                      The allowed flags are derived from the installed setup.py --help at start,
#                      so whatever the current release accepts is accepted; later flags override
#                      the explicit env vars above. Setup regenerates "args" on every recreate, so
#                      engine-only flags do not belong here — use EXTRA_USER_ARGS.
#                      See docs/RUNTIME.md.                                   (default: empty)
#   EXTRA_USER_ARGS  space-separated engine flags written into the run config's "user_args" after
#                    setup, deduped on every recreate; user_args is carried over by setup.py, so
#                    they survive. The allowed flags are derived from the installed strata-poly
#                    --help at start. See docs/RUNTIME.md.                     (default: empty)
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
EXTRA_SETUP_FLAGS=${EXTRA_SETUP_FLAGS:-}
EXTRA_USER_ARGS=${EXTRA_USER_ARGS:-}

# Fallback list of setup.py flags for EXTRA_SETUP_FLAGS, used only when `setup.py --help` cannot be
# read at start; normally the allowed flags are derived from the installed setup.py itself.
SETUP_FLAG_ALLOWLIST="--family --model --context --rope-scaling --rope-scale --kv --vision --vision-tokens \
--experimental-speed-projection --port --gpu --gpus --gpu-roles --layer-split --no-remote-expert-opt \
--host --api-key --no-browser --browser --data-dir --move-data --set-default-data-dir --models-dir \
--feed --gguf-dir --yes --setup --no-start --output --update --rollback-engine --build \
--max-compatibility --source --prepare-pack --inspect --custom-gguf --cuda --prebuilt --check \
--calibrate --draft-vocab --low-ram --resident-budget-gib --vram-reserve-mib --mtp --no-draft \
--drafter --parallel --warm-start --replicas --replica-profile --kv-streaming --basinkv \
--basinkv-resident --basinkv-cap --basinkv-index --basinkv-kv-quant --basinkv-alpha --basinkv-beta \
--inkling-small-card --backend"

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
  if [ -n "$EXTRA_SETUP_FLAGS" ]; then
    # Derive the allowed flags from the installed setup.py itself, so a new upstream release's
    # flags are accepted without editing this file; the baked-in list is only a fallback.
    derived=$(.venv/bin/python setup.py --help 2>/dev/null | grep -oE -- '--[A-Za-z][A-Za-z0-9-]*' | sort -u | tr '\n' ' ')
    if [ -z "$derived" ]; then
      echo "polystrata: warning: setup.py --help unreadable — falling back to the baked-in flag list" >&2
      derived="$SETUP_FLAG_ALLOWLIST"
    fi
    # set -f: no pathname expansion while splitting/validating — a "*" in the value must never
    # become filenames. Word splitting still happens, which is what the space-separated list needs.
    set -f
    for tok in $EXTRA_SETUP_FLAGS; do
      case "$tok" in
        --*)
          case " $derived " in
            *" $tok "*) ;;
            *) echo "polystrata: EXTRA_SETUP_FLAGS: unknown setup.py flag '$tok' — the installed setup.py does not list it (docs/RUNTIME.md, Advanced flags)" >&2
               exit 1 ;;
          esac
          ;;
        *)
          # A value: only inert characters (no shell metacharacters, no glob characters).
          bad=$(printf '%s' "$tok" | tr -d 'A-Za-z0-9_.:=/@,+-')
          if [ -n "$bad" ]; then
            echo "polystrata: EXTRA_SETUP_FLAGS: illegal characters in '$tok'" >&2
            exit 1
          fi
          ;;
      esac
    done
    echo "polystrata: extra setup flags: $EXTRA_SETUP_FLAGS"
    set -- "$@" $EXTRA_SETUP_FLAGS
    set +f
  fi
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

# EXTRA_USER_ARGS: the same mechanism, generic. setup.py regenerates "args" on every recreate but
# carries "user_args" over (strata_control/user_args.py), so engine flags set here survive — and each
# occurrence is removed before the new one is appended, so a changed value is idempotent on recreate.
if [ -n "$EXTRA_USER_ARGS" ]; then
  echo "polystrata: extra engine flags -> user_args: $EXTRA_USER_ARGS"
  CFG="$CFG" EXTRA_USER_ARGS="$EXTRA_USER_ARGS" .venv/bin/python - <<'PYEOF'
import json, os, re, subprocess, sys

path = os.environ["CFG"]
raw = os.environ.get("EXTRA_USER_ARGS", "")
# Fallback list of strata-poly engine flags, used only when the engine's --help cannot be read;
# normally the allowed flags are derived from the installed engine itself, so whatever the current
# strata-poly release accepts is accepted without editing this file.
FALLBACK = set("""--max-context --threads --vram-reserve-mib --vram-pool --layer-split --expert-gpu
--expert-gpu-reserve-mib --expert-profile --no-gpu-experts --any-node --pin-workers --window --lookup
--no-draft --draft-model --dflash2 --draft-vocab --no-graphs --kv-whole --kv-resident --basinkv
--basinkv-resident --basinkv-cap --basinkv-index --basinkv-kv-quant --basinkv-alpha --basinkv-beta
--expert-swaps --ram-experts-mib --lock-experts --cold-lut --cold-q2-lut --prompt-batch --stage-mib
--stage-ahead --stage-ring --stage-next --stage-read-mib --cpu-share --prompt-cache
--prompt-cache-every --conversation-cache-mib --conversation-cache-slots
--conversation-cache-min-tokens --conversation-cache-min-free-mib --pinned-session --pin-dir
--pin-cache-mib --batch --slots --batch-mtp --check-batch --check-stagger --eos-ids --temperature
--top-k --top-p --min-p --seed --images --image-pad --dump-layers --top-probs --follow --tail-skip
--defer-rank --route-top --skip-weight --cache-bias --attn-requant --loop-bf16 --no-loop-bf16
--loopcd-hidden --loop-adapter --loop-passes --loop-depth --loopcd-ref --prompt-int8
--no-prompt-int8""".split())
SAFE = re.compile(r"^[A-Za-z0-9_.:=/@,+-]+$")   # inert value characters only (no glob/metacharacters)

# The engine binary named by the config ("exe"), so the derived list matches the installed engine.
engine = "/opt/polystrata/terminal/engine-poly/strata-poly"
try:
    with open(path) as f:
        engine = json.load(f).get("exe") or engine
except Exception:
    pass
derived = set()
try:
    out = subprocess.run([engine, "--help"], capture_output=True, text=True, timeout=60).stdout
    derived = set(re.findall(r"--[A-Za-z][A-Za-z0-9-]*", out))
except Exception:
    pass
if derived:
    ALLOW = derived
else:
    ALLOW = FALLBACK
    print("polystrata: warning: strata-poly --help unreadable — falling back to the baked-in flag list", file=sys.stderr)

tokens = raw.split()
pairs, i = [], 0
while i < len(tokens):
    tok = tokens[i]
    if not tok.startswith("--"):
        sys.exit("polystrata: EXTRA_USER_ARGS: '%s' is not a flag — flags start with --" % tok)
    if tok not in ALLOW:
        sys.exit("polystrata: EXTRA_USER_ARGS: unknown engine flag '%s' — the installed strata-poly does not list it (docs/RUNTIME.md, Advanced flags)" % tok)
    val = None
    if i + 1 < len(tokens) and not tokens[i + 1].startswith("--"):
        val = tokens[i + 1]
        if not SAFE.match(val):
            sys.exit("polystrata: EXTRA_USER_ARGS: illegal value for %s: '%s'" % (tok, val))
        i += 1
    pairs.append((tok, val))
    i += 1

with open(path) as f:
    cfg = json.load(f)
ua = list(cfg.get("user_args") or [])

def drop(ua, flag):                   # remove a stale occurrence of the flag and its value
    out, j = [], 0
    while j < len(ua):
        if ua[j] == flag:
            j += 1
            if j < len(ua) and not ua[j].startswith("--"):
                j += 1
            continue
        out.append(ua[j])
        j += 1
    return out

for flag, val in pairs:
    ua = drop(ua, flag)
    ua.append(flag)
    if val is not None:
        ua.append(val)
cfg["user_args"] = ua
with open(path, "w") as f:
    json.dump(cfg, f, indent=1)
print("polystrata: user_args now: " + " ".join(ua))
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
