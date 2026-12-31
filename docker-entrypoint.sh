#!/bin/sh
# First start: prepare a pack for every GGUF model found under /models, then serve.
# Later starts (same container): the configs already exist, the server starts directly.
# Recreated container: setup.py reruns per model, but the engine, the Python env and
# the /data packs are all already there, so it only rewrites the configs — no downloads,
# no compile.
#
# Environment (all optional; see .env.example):
#   GGUF_DIR   the model's GGUF folder (shards inside it), or — with SINGLE_MODEL=off — a root
#              of tier folders: every direct subdirectory holding a *-00001-of-*.gguf (or a
#              single .gguf) is one
#              model, served alongside the others.  Mounted read-only           (default /models)
#   MODEL_DIR  alias for the model folder; wins over GGUF_DIR when set. Lets you keep the ai-models
#              ROOT at /models (so --dflash2 / PLE sibling paths still resolve) while pointing this
#              container at one sub-folder: -e MODEL_DIR=/models/Qwen4-...        (default = GGUF_DIR)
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
#   REASONING_LOOP_RECOVERY  stop | recover | wrap | off — what to do when a reply's reasoning
#                repeats whole passages (server opt-in, off by default): stop ends the reply,
#                recover (or true/on/yes) restarts it once with looser sampling, wrap closes the
#                thinking and answers, off writes false. Written into every config like
#                API_MONITOR; empty = leave the config's choice. "wrap" needs upstream poly.14+.
#                                                                                    (default: empty)
#   REPEAT_STOP_TOKENS  whole number >= 0 — end a reply when one token repeats this many times
#                in a row (server default 256; 0 = off). Written into every config; empty =
#                leave the config's choice.                                       (default: empty)
#   REASONING_BUDGET_TOKENS  whole number >= 0 — cap every request's thinking at this many
#                tokens, then wrap up and answer (0 = no cap). Written into every config;
#                empty = leave the config's choice. A request's own budget still wins.
#                                                                                    (default: empty)
#   ANSWER_ROOM  true | false (also on/off) — the server's answer room, on by default: a
#                thinking reply with no budget of its own is wrapped up once thinking reaches
#                3/4 of its token budget (max_tokens when given, else the context), so the
#                answer has room. false writes "answer_room": false into every config —
#                thinking then runs until the budget/context ends it (long-horizon tasks, or
#                when your harness has its own loop guard). Written into every config like
#                API_MONITOR; empty = leave the config's choice (the server default is on).
#                                                                                    (default: empty = on)
#   DECENSOR     auto | off | /path/to/map.gguf — refusal-basis projection map. auto extracts
#                and caches a map per model/tokenizer on first start (one-time engine load);
#                a path uses an existing controlvector GGUF (e.g. a llamAmpere decensor map);
#                off writes false. Written into every config; empty = leave the config's choice.
#                                                                                    (default: empty)
#   DECENSOR_STRENGTH  projection strength when DECENSOR is set                    (default: 1.0)
#   DECENSOR_CACHE_DIR cache folder for auto-extracted maps inside the container  (default: /data/decensor)
#   PORT       server port                                             (default 8080)
#   HOST       listen address                                          (default 0.0.0.0)
#   API_KEY    key clients must present                                (default: empty)
#   DATA_DIR   where the prepared pack lives (keep it on a volume)     (default /data/models)
#   LOG_DIR    a folder inside the container where EVERY model's engine log is written: setup.py
#              stores the log path in each strata-*.json ("log") and the entrypoint points them
#              all here, so one bind mount collects every log and adding a model needs no new
#              mount.  Empty = the old behaviour: each log stays next to its config inside the
#              container filesystem (lost on recreate).               (default: empty)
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
#   MODEL_DEFAULT  which detected model to serve when several are mounted at /models: its config
#                    file name, config stem, "model_name" or "display_name", exactly (case aside)
#                    — the same names a request's "model" may use. Empty = the newest config,
#                    as before.                                                (default: empty)
#   LAZY_LOAD    on | off — write lazy_load + switch_on_request into the served config: the server
#                    starts with nothing in memory, and the first request (or any request naming
#                    an installed model) loads it. On by default; off restores the old behaviour
#                    (the default model loads at start).
set -eu

ROOT=/opt/polystrata
GGUF_DIR=${GGUF_DIR:-/models}
# MODEL_DIR is an alias for the model folder; if set it wins over GGUF_DIR. Lets a llama-swap
# entry keep -v .../ai-models:/models (the root, so --dflash2 / PLE sibling paths still resolve)
# while pointing this container at one sub-folder: -e MODEL_DIR=/models/Qwen4-35B-A3B-UD-Q4_K_XL.
MODEL_DIR=${MODEL_DIR:-$GGUF_DIR}
SINGLE_MODEL=${SINGLE_MODEL:-on}
case $(printf '%s' "$SINGLE_MODEL" | tr 'A-Z' 'a-z') in
  on|true|1|yes)   SINGLE_MODEL=true ;;
  off|false|0|no)  SINGLE_MODEL=false ;;
  *) echo "polystrata: SINGLE_MODEL must be on or off, not '$SINGLE_MODEL'" >&2; exit 1 ;;
esac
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
MODEL_DEFAULT=${MODEL_DEFAULT:-}
LAZY_LOAD=${LAZY_LOAD:-on}
case $(printf '%s' "$LAZY_LOAD" | tr 'A-Z' 'a-z') in
  on|true|1|yes)  LAZY_LOAD=true ;;
  off|false|0|no) LAZY_LOAD=false ;;
  *) echo "polystrata: LAZY_LOAD must be on or off, not '$LAZY_LOAD'" >&2; exit 1 ;;
esac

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
--inkling-small-card --backend --attn-requant --loop-bf16 --remote-expert-opt --tail-skip"

# Find the model(s) to serve.  SINGLE_MODEL (default on) = one folder, no scanning: use
# MODEL_DIR/GGUF_DIR directly as a single tier.  This is what llama-swap wants — mount the root
# at /models so --dflash2 / PLE sibling paths still resolve, then point this container at ONE
# sub-folder; other models under the root are NOT set up (so incompatible KV/flags never clash).
# SINGLE_MODEL=off restores the legacy multi-model behaviour: every direct subdirectory holding a
# *-00001-of-*.gguf (or a single .gguf) is one model, served alongside the others.
TIERS=""
if [ "$SINGLE_MODEL" = "true" ]; then
  # Single model: the model GGUF (shards or a single file) must sit INSIDE the named folder.
  # A sub-folder is NOT this model — never treat $MODEL_DIR as a tier when only its children hold
  # GGUFs (that used to set TIERS=$MODEL_DIR and then skip it for having no shard-1).
  if find "$MODEL_DIR" -maxdepth 1 \( -name "*-00001-of-*.gguf" -o -name "*.gguf" \) 2>/dev/null | grep -q .; then
    TIERS="$MODEL_DIR"
  else
    # Not inside: look exactly one level down for folders that DO hold a model GGUF (split or
    # single). One candidate is used with a notice; several means the pointer is wrong — say so
    # and name them, don't guess.
    CANDIDATES=$(find "$MODEL_DIR" -mindepth 2 -maxdepth 2 -name "*.gguf" \
                   ! -name "mmproj*" ! -name "*ngram*" ! -name "*engram*" 2>/dev/null |
                 sed 's|/[^/]*$||' | sort -u || true)
    NCAND=$(printf '%s\n' "$CANDIDATES" | grep -c . || true)
    if [ "$NCAND" = "1" ]; then
      TIERS="$CANDIDATES"
      echo "polystrata: single model — $MODEL_DIR holds no GGUF itself; using the one folder below it:" >&2
      echo "  - $TIERS        (set MODEL_DIR/GGUF_DIR there to silence this)" >&2
    elif [ "$NCAND" -gt 1 ]; then
      echo "polystrata: SINGLE_MODEL=on but $MODEL_DIR has no GGUF of its own; it holds these model folders:" >&2
      for c in $CANDIDATES; do echo "  - $c"; done
      echo "  Point MODEL_DIR (or GGUF_DIR) at the ONE folder to serve, e.g.:" >&2
      echo "    -e MODEL_DIR=$(printf '%s\n' "$CANDIDATES" | head -1)" >&2
      exit 1
    else
      echo "polystrata: no GGUF files in $MODEL_DIR (SINGLE_MODEL=on)" >&2
      echo "  Mount the model's folder (its shards, or its single .gguf) there, or point MODEL_DIR/GGUF_DIR at it." >&2
      exit 1
    fi
  fi
else
  if [ -d "$GGUF_DIR" ]; then
    TIERS=$(find "$GGUF_DIR" -mindepth 2 -maxdepth 2 -name "*.gguf" \
              ! -name "mmproj*" ! -name "*ngram*" ! -name "*engram*" 2>/dev/null |
            sed 's|/[^/]*$||' | sort -u || true)
    if [ -z "$TIERS" ] && find "$GGUF_DIR" -maxdepth 1 -name "*.gguf" ! -name "mmproj*" ! -name "*ngram*" ! -name "*engram*" 2>/dev/null | grep -q .; then
      TIERS="$GGUF_DIR"
    fi
  fi
  if [ -z "$TIERS" ] && [ -d "$GGUF_DIR" ]; then
    # Legacy fallback: a single-file model (no split shards).
    SHARD=$(find "$GGUF_DIR" -maxdepth 2 -name "*.gguf" ! -name "mmproj*" ! -name "*ngram*" ! -name "*engram*" -printf '%s\t%p\n' 2>/dev/null | sort -rn | head -1 | cut -f2- || true)
    [ -n "$SHARD" ] && TIERS=$(dirname "$SHARD")
  fi
fi
if [ -z "$TIERS" ]; then
  echo "polystrata: no .gguf files in $GGUF_DIR" >&2
  echo "  Mount the model's folder (its shards, or its single .gguf) there, or a root of" >&2
  echo "  model folders, e.g.:" >&2
  echo "    -v /path/to/models-root:/models:ro" >&2
  exit 1
fi
echo "polystrata: model folder(s) under $GGUF_DIR (SINGLE_MODEL=$SINGLE_MODEL):"
for t in $TIERS; do echo "  - $t"; done

cd "$ROOT/terminal"

# Validate EXTRA_SETUP_FLAGS once, against the installed setup.py itself, so a new
# upstream release's flags are accepted without editing this file; the baked-in list
# is only a fallback.
EXTRA_SETUP_EXTRA=""
if [ -n "$EXTRA_SETUP_FLAGS" ]; then
  derived=$(.venv/bin/python setup.py --help 2>&1 | grep -oE -- '--[A-Za-z][A-Za-z0-9-]*' | sort -u | tr '\n' ' ')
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
  set +f
  echo "polystrata: extra setup flags: $EXTRA_SETUP_FLAGS"
  EXTRA_SETUP_EXTRA=1
fi

# Setup per model. The configs live in the container filesystem and are lost on
# recreate, so every detected model gets its setup run unless an existing config
# already references it — the /data pack makes a re-run cheap (no downloads, no
# compile), but a running container with one config must not skip a second model.
# The first model's run prints the whole init (banner, PC check, packages, engine);
# later models print only their own section, so the instructions do not repeat
# once per model folder.
INIT_SHOWN=0
for tier in $TIERS; do
  FIRST_SHARD=$(find "$tier" -maxdepth 1 -name "*-00001-of-*.gguf" 2>/dev/null | sort | head -1 || true)
  if [ -z "$FIRST_SHARD" ]; then
    # Not a split model: a single .gguf folder (NemoChonk, glimmer, ...). Accept any top-level
    # .gguf that is not a side file — the vision encoder (mmproj*) or a PLE/engram n-gram
    # table — largest wins, so the model body is what identifies the tier.
    FIRST_SHARD=$(find "$tier" -maxdepth 1 -name "*.gguf" ! -name "mmproj*" ! -name "*ngram*" ! -name "*engram*" -printf '%s\t%p\n' 2>/dev/null | sort -rn | head -1 | cut -f2- || true)
  fi
  if [ -z "$FIRST_SHARD" ]; then
    echo "polystrata: warning: $tier has no .gguf file (split shard or single), skipping" >&2
    continue
  fi
  BASE=$(basename "$FIRST_SHARD")
  if ls strata-*.json >/dev/null 2>&1 && grep -lF -- "$BASE" strata-*.json >/dev/null 2>&1; then
    echo "polystrata: $tier is already configured"
    continue
  fi
  echo "polystrata: preparing the pack for $tier (engine and Python are already in the image)"
  mkdir -p "$DATA_DIR"
  set -- --yes --custom-gguf "$tier" \
         --context "$CONTEXT" --kv "$KV" --mtp "$MTP" --vision "$VISION" \
         --port "$PORT" --host "$HOST" --data-dir "$DATA_DIR" --no-start
  [ -n "${PARALLEL:-}" ] && set -- "$@" --parallel "$PARALLEL"
  [ -n "$API_KEY" ] && set -- "$@" --api-key "$API_KEY"
  if [ -n "$EXTRA_SETUP_EXTRA" ]; then
    set -f
    set -- "$@" $EXTRA_SETUP_FLAGS
    set +f
  fi
  if [ "$INIT_SHOWN" = "0" ]; then
    ( cd "$ROOT" && ./setup.sh "$@" )
  else
    # Keep the exit code: on failure the whole output is shown and the entrypoint stops.
    set +e
    setup_out=$( cd "$ROOT" && ./setup.sh "$@" 2>&1 )
    setup_rc=$?
    set -e
    if [ "$setup_rc" -ne 0 ]; then
      printf '%s\n' "$setup_out"
      exit "$setup_rc"
    fi
    # Drop the shared preamble — everything before this model's own first step
    # (the banner and the steps every model repeats: PC check, packages, engine).
    # If no step marker is found (an upstream release renamed them), print all of it.
    printf '%s\n' "$setup_out" | awk '
      /^=== Step [5-9]:/ { show = 1 }
      show { print; next }
      { if (buf != "") buf = buf "\n" $0; else buf = $0 }
      END { if (!show && buf != "") print buf }
    '
  fi
  INIT_SHOWN=1
done

# LOG_DIR: point every config's engine log at one folder inside the container, so a
# single bind mount collects the logs of every model — including a model added later,
# whose setup regenerates its config with the old log path and this rewrite moves it
# again.  Idempotent: an unchanged config is left untouched and nothing is printed.
if [ -n "$LOG_DIR" ]; then
  mkdir -p "$LOG_DIR"
  LOG_DIR="$LOG_DIR" .venv/bin/python - <<'PYEOF'
import glob, json, os

log_dir = os.path.abspath(os.environ["LOG_DIR"])
changed = 0
for path in sorted(glob.glob("strata-*.json")):
    with open(path, encoding="utf-8") as f:
        cfg = json.load(f)
    old = str(cfg.get("log") or "")
    name = os.path.basename(old) if old else os.path.splitext(os.path.basename(path))[0] + ".log"
    new = os.path.join(log_dir, name)
    if old != new:
        cfg["log"] = new
        with open(path, "w", encoding="utf-8") as f:
            json.dump(cfg, f, indent=1)
        changed += 1
        print("polystrata: %s log -> %s" % (path, new))
if changed:
    print("polystrata: %d config(s) write their log to %s" % (changed, log_dir))
PYEOF
fi

# Apply KV_RESIDENT / EXTRA_USER_ARGS / API_MONITOR / the loop-guard envs / ANSWER_ROOM to EVERY config, not just the
# served one: the server may load any installed model on a /model switch, and the
# new model's own config then supplies its engine args.  setup.py regenerates
# "args" on every recreate but carries "user_args" over
# (strata_control/user_args.py), and each occurrence is removed before the new
# one is appended, so a changed value is idempotent on recreate.
if [ -n "$KV_RESIDENT" ] || [ -n "$EXTRA_USER_ARGS" ] || [ -n "$API_MONITOR" ] || \
   [ -n "$REASONING_LOOP_RECOVERY" ] || [ -n "$REPEAT_STOP_TOKENS" ] || [ -n "$REASONING_BUDGET_TOKENS" ] || \
   [ -n "$ANSWER_ROOM" ] || [ -n "$DECENSOR" ] || [ -n "$DECENSOR_STRENGTH" ] || [ -n "$DECENSOR_CACHE_DIR" ]; then
  KV_RESIDENT="$KV_RESIDENT" EXTRA_USER_ARGS="$EXTRA_USER_ARGS" \
  API_MONITOR="$API_MONITOR" \
  REASONING_LOOP_RECOVERY="$REASONING_LOOP_RECOVERY" \
  REPEAT_STOP_TOKENS="$REPEAT_STOP_TOKENS" \
  REASONING_BUDGET_TOKENS="$REASONING_BUDGET_TOKENS" \
  ANSWER_ROOM="$ANSWER_ROOM" \
  DECENSOR="$DECENSOR" DECENSOR_STRENGTH="$DECENSOR_STRENGTH" DECENSOR_CACHE_DIR="$DECENSOR_CACHE_DIR" \
  .venv/bin/python - <<'PYEOF'
import fnmatch, glob, json, os, re, subprocess, sys

paths = sorted(glob.glob("strata-*.json"))
kv = os.environ.get("KV_RESIDENT", "")
raw = os.environ.get("EXTRA_USER_ARGS", "")
monitor = os.environ.get("API_MONITOR", "").strip().lower()
if monitor and monitor not in ("on", "true", "1", "yes", "off", "false", "0", "no"):
    sys.exit("polystrata: API_MONITOR must be on or off, not '%s'"
             % os.environ["API_MONITOR"])
monitor = {"on": True, "true": True, "1": True, "yes": True}.get(monitor) \
    if monitor else None

# Loop guards: written into every config below, like api_monitor. Empty = leave the
# config's choice (setup/server default); "off" writes false so a value an earlier
# start wrote can be undone from .env alone.
loop_raw = os.environ.get("REASONING_LOOP_RECOVERY", "").strip().lower()
if loop_raw not in ("", "stop", "recover", "wrap", "off", "true", "on", "yes"):
    sys.exit("polystrata: REASONING_LOOP_RECOVERY must be stop, recover, wrap or off, not '%s'"
             % os.environ["REASONING_LOOP_RECOVERY"])
loop_rec = {"": None, "off": False, "true": "recover", "on": "recover", "yes": "recover"}.get(loop_raw, loop_raw)

def _int_env(name):
    raw = os.environ.get(name, "").strip()
    if not raw:
        return None
    if not raw.isdigit():
        sys.exit("polystrata: %s must be a whole number >= 0, not '%s'" % (name, os.environ[name]))
    return int(raw)

repeat_stop = _int_env("REPEAT_STOP_TOKENS")
reasoning_budget = _int_env("REASONING_BUDGET_TOKENS")

# Answer room: written into every config below, like api_monitor. Empty = leave the
# config's choice (the server treats an absent key as on: cfg.get(...) is not False);
# false writes JSON false so a value an earlier start wrote can be undone from .env alone.
answer_raw = os.environ.get("ANSWER_ROOM", "").strip().lower()
if answer_raw not in ("", "true", "false", "on", "off", "yes", "no", "1", "0"):
    sys.exit("polystrata: ANSWER_ROOM must be true or false, not '%s'"
             % os.environ["ANSWER_ROOM"])
answer_room = {"": None, "true": True, "on": True, "yes": True, "1": True,
               "false": False, "off": False, "no": False, "0": False}[answer_raw]

# Decensor: written into every config like api_monitor. Empty = leave the config's
# choice; off writes false; auto/on enables auto-extract+cache; anything else is a map
# path. Strength/cache dir can be supplied alongside.
dec_raw = os.environ.get("DECENSOR", "").strip()
dec_strength_raw = os.environ.get("DECENSOR_STRENGTH", "").strip()
dec_cache = os.environ.get("DECENSOR_CACHE_DIR", "").strip()
decensor = None
if dec_raw:
    low = dec_raw.lower()
    if low in ("off", "false", "0", "no", "none"):
        decensor = False
    else:
        if not dec_cache and os.path.isdir("/data"):
            dec_cache = "/data/decensor"
        spec = "auto" if low in ("on", "true", "1", "yes", "auto") else dec_raw
        strength = None
        if dec_strength_raw:
            try:
                strength = float(dec_strength_raw)
            except ValueError:
                sys.exit("polystrata: DECENSOR_STRENGTH must be a number, not '%s'" % dec_strength_raw)
            if not (strength > 0.0):
                sys.exit("polystrata: DECENSOR_STRENGTH must be greater than 0")
        if strength is not None or dec_cache:
            decensor = {"map": spec}
            if strength is not None:
                decensor["strength"] = strength
            if dec_cache:
                decensor["cache_dir"] = dec_cache
        else:
            decensor = spec
elif dec_strength_raw or dec_cache:
    sys.exit("polystrata: set DECENSOR to use DECENSOR_STRENGTH / DECENSOR_CACHE_DIR")

# Fallback list of strata-poly engine flags, used only when the engine's --help
# cannot be read; normally the allowed flags are derived from the installed
# engine itself, so whatever the current release accepts is accepted without
# editing this file.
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
--no-prompt-int8 --ple-direct --ple-gguf --ple-mmap --kv --kv-sparse --mtp-window --model --serve
--shard --tokens --max-new --vram-physical --vram-pool-physical --basinkv-qsa --basinkv-hot-quant
--basinkv-paged --basinkv-pool-mib --batch-mtp-cap --batch-mtp-max-seqs --batch-mtp-min-hit
--conversation-cache-dir --conversation-cache-disk-dir --conversation-cache-disk-mib
--conversation-cache-disk-min-tokens --conversation-cache-disk-queue-mib
--conversation-cache-prefault-mib --cache-bias-from-rank --checkpoint-dtype --consensus-bias
--dense-requant --draft-cache-boost --draft-head-q4 --draft-screen --draft-vocab-file --dmtp
--dmtp-conf-cut --dmtp-full-window --dmtp-weights --draw-temp --gpu-route-top --gpu-skip-min
--gpu-skip-weight --hc-fp8 --leviathan --metal-memory --metal-optimize --no-metal-optimize
--no-pool-uncached --no-tail-renorm --no-stochastic-mtp --stochastic-mtp --park-checkpoints
--partial-window --pool-uncached --prefill-cache-bias --prefill-cache-bias-max --prefill-prefetch
--prefill-skip-weight --shared-prefix-dir --shared-prefix-mib --snap-dtype --swap-adaptive
--tail-renorm --trace-events""".split())
SAFE = re.compile(r"^[A-Za-z0-9_.:=/@,+-]+$")   # inert value characters only (no glob/metacharacters)

# The engine binary named by each config ("exe"), so the derived list matches
# the installed engine; derived once per engine and cached.
_allow, _warned = {}, False
def allow_for(cfg):
    global _warned
    exe = cfg.get("exe") or "/opt/polystrata/terminal/engine-poly/strata-poly"
    if exe not in _allow:
        derived = set()
        try:
            # strata-poly prints its usage to stderr and exits non-zero for
            # --help (even with --model), so both streams must be searched.
            proc = subprocess.run([exe, "--help"], capture_output=True, text=True,
                                  timeout=60)
            derived = set(re.findall(r"--[A-Za-z][A-Za-z0-9-]*",
                                     (proc.stdout or "") + (proc.stderr or "")))
        except Exception:
            pass
        _allow[exe] = derived
    if _allow[exe]:
        return _allow[exe]
    if not _warned:
        _warned = True
        print("polystrata: warning: strata-poly --help unreadable — falling back "
              "to the baked-in flag list", file=sys.stderr)
    return FALLBACK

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

def find_under(root, name, depth=3):  # first file called `name` at most `depth` folders down
    base = root.rstrip("/").count("/")
    for dirpath, dirnames, filenames in os.walk(root):
        if dirpath.count("/") - base > depth:
            dirnames[:] = []
        if name in filenames:
            return os.path.join(dirpath, name)
    return None

def find_under_glob(root, pat, depth=3):  # first file whose name matches `pat`, same depth limit
    base = root.rstrip("/").count("/")
    for dirpath, dirnames, filenames in os.walk(root):
        if dirpath.count("/") - base > depth:
            dirnames[:] = []
        for fn in sorted(filenames):
            if fnmatch.fnmatch(fn, pat):
                return os.path.join(dirpath, fn)
    return None

for path in paths:
    with open(path) as f:
        cfg = json.load(f)
    ua = list(cfg.get("user_args") or [])
    if kv:
        ua = drop(ua, "--kv-resident")
        ua += ["--kv-resident", kv]
    if raw:
        tokens = raw.split()
        i = 0
        while i < len(tokens):
            tok = tokens[i]
            if not tok.startswith("--"):
                sys.exit("polystrata: EXTRA_USER_ARGS: '%s' is not a flag — flags start with --" % tok)
            if tok not in allow_for(cfg):
                sys.exit("polystrata: EXTRA_USER_ARGS: unknown engine flag '%s' — the installed strata-poly does not list it (docs/RUNTIME.md, Advanced flags)" % tok)
            val = None
            if i + 1 < len(tokens) and not tokens[i + 1].startswith("--"):
                val = tokens[i + 1]
                if not SAFE.match(val):
                    sys.exit("polystrata: EXTRA_USER_ARGS: illegal value for %s: '%s'" % (tok, val))
                i += 1
            ua = drop(ua, tok)
            ua.append(tok)
            if val is not None:
                ua.append(val)
            i += 1
    cfg["user_args"] = ua
    # A split model whose second shard (its PLE/engram n-gram table) is not beside its first
    # would die deep inside the engine ("cannot open ...-00002-of-00002.gguf"), minutes into
    # the start and after any decensor extraction.  Resolve it here instead: honour an
    # explicit --ple-gguf, else look for the sibling under the models root and add
    # --ple-gguf by itself, else fail now with the remedy.  This runs AFTER EXTRA_USER_ARGS is
    # merged into ua above, so an explicit --ple-gguf from the environment is visible here.
    gen = list(cfg.get("args") or [])
    model = None
    for i, a in enumerate(gen):
        if a in ("--model", "--native") and i + 1 < len(gen):
            model = gen[i + 1]
            break
    if model and not os.path.isabs(model) and cfg.get("cwd"):
        model = os.path.abspath(os.path.join(cfg["cwd"], model))
    if model and "--no-ple" not in gen and "--ple-gguf" not in ua:
        m = re.search(r"-(\d{5,})-of-(\d{5,})\.gguf$", model)
        if m:
            sibling = model[:m.start()] + "-%05d-of-%s.gguf" % (int(m.group(1)) + 1, m.group(2))
            if not os.path.isfile(sibling):
                root = os.environ.get("POLYSTRATA_MODELS_ROOT", "/models")
                found = find_under(root, os.path.basename(sibling))
                via = "shard"
                if not found:
                    # Some setups keep the PLE table in its own folder under another name
                    # ("…-engram-BF16.gguf_file"); accept that too rather than failing.
                    found = find_under_glob(root, "*engram*")
                    via = "engram table"
                if found and "--ple-gguf" in allow_for(cfg):
                    ua = drop(ua, "--ple-gguf") + ["--ple-gguf", found]
                    print("polystrata: %s: the PLE/engram %s is not beside %s; found %s — using --ple-gguf"
                          % (path, via, model, found))
                elif found:
                    print("polystrata: warning: %s: found %s but the installed strata-poly does not "
                          "list --ple-gguf; leaving it out" % (path, found), file=sys.stderr)
                elif not found:
                    sys.exit("polystrata: %s: the PLE/engram shard %s of %s is neither beside it nor "
                             "under %s — put both shards of the model in one folder, or set "
                             "EXTRA_USER_ARGS=--ple-gguf /abs/path" % (path, sibling, model, root))
    if "--ple-gguf" in ua:              # a stored/explicit path that no longer exists fails here
        try:
            i = ua.index("--ple-gguf")
            ple_path = ua[i + 1]
        except (ValueError, IndexError):
            ple_path = None
        if ple_path and not os.path.isfile(ple_path):
            sys.exit("polystrata: %s: --ple-gguf names %s, which does not exist — fix the path or "
                     "remove it from EXTRA_USER_ARGS" % (path, ple_path))
    if monitor is not None:   # "off" is a choice too: write false, as before
        # A real JSON boolean: server.py tests `cfg.get("api_monitor") is True`,
        # so the string "true" is not enough.
        cfg["api_monitor"] = monitor
    if loop_rec is not None:   # "off" is a choice too: write false, as with api_monitor
        cfg["reasoning_loop_recovery"] = loop_rec
    if repeat_stop is not None:
        cfg["repeat_stop_tokens"] = repeat_stop
    if reasoning_budget is not None:
        cfg["reasoning_budget_tokens"] = reasoning_budget
    if answer_room is not None:   # "false" is a choice too: write false, as with api_monitor
        # A real JSON boolean: the server tests `cfg.get("answer_room") is not False`.
        cfg["answer_room"] = answer_room
    if decensor is not None:
        cfg["decensor"] = decensor
    with open(path, "w") as f:
        json.dump(cfg, f, indent=1)
    guards = []
    if loop_rec is not None:
        guards.append("reasoning_loop_recovery=%r" % (loop_rec,))
    if repeat_stop is not None:
        guards.append("repeat_stop_tokens=%d" % repeat_stop)
    if reasoning_budget is not None:
        guards.append("reasoning_budget_tokens=%d" % reasoning_budget)
    if guards:
        print("polystrata: %s loop guards: %s" % (path, " ".join(guards)))
    if answer_room is not None:
        print("polystrata: %s answer_room: %s" % (path, "on" if answer_room else "off"))
    if decensor is not None:
        print("polystrata: %s decensor: %r" % (path, decensor))
    print("polystrata: %s user_args now: %s" % (path, " ".join(ua)))
PYEOF
fi

# Pick the config to serve, and make it start idle.  MODEL_DEFAULT names it
# exactly (case aside) — config file name, its stem, "model_name" or
# "display_name", the same names a request's "model" may use; empty keeps the
# old behaviour (the newest config).  The served config also gets lazy_load +
# switch_on_request (LAZY_LOAD=off restores load-at-start): the server comes
# up with nothing in memory, and the first request — naming whichever installed
# model it likes — loads it.  Only one model is ever in memory; the engine
# restarts between models (measured 8–16 s).
CFG=$(MODEL_DEFAULT="$MODEL_DEFAULT" LAZY_LOAD="$LAZY_LOAD" .venv/bin/python - <<'PYEOF'
import glob, json, os, sys

def warn(m):
    print("polystrata: " + m, file=sys.stderr)

paths = sorted(glob.glob("strata-*.json"), key=os.path.getmtime, reverse=True)
if not paths:
    sys.exit("polystrata: setup wrote no config (strata-*.json) — see the log above")

wanted = os.environ.get("MODEL_DEFAULT", "").strip()
lazy = os.environ.get("LAZY_LOAD", "true") == "true"

sel = paths[0]
if wanted:
    low = wanted.lower()
    hits = []
    for p in paths:
        try:
            cfg = json.loads(open(p, encoding="utf-8").read())
        except ValueError:
            cfg = {}
        names = [os.path.basename(p), os.path.splitext(os.path.basename(p))[0]]
        names += [str(cfg[k]) for k in ("model_name", "display_name") if cfg.get(k)]
        if any(low == n.lower() for n in names):
            hits.append(p)
    if not hits:
        sys.exit("polystrata: MODEL_DEFAULT '%s' matches no detected config (%s)"
                 % (wanted, ", ".join(paths)))
    if len(hits) > 1:
        warn("MODEL_DEFAULT '%s' matches several configs; using the newest" % wanted)
    sel = hits[0]
elif len(paths) > 1:
    warn("%d configs detected; serving the newest (%s) — set MODEL_DEFAULT to choose"
         % (len(paths), sel))

if lazy:
    with open(sel, encoding="utf-8") as f:
        cfg = json.load(f)
    # Real JSON booleans: server.py tests `cfg.get(...) is True`.  lazy_load is
    # honoured from the config file at start-up (runconfig's check() only guards
    # the web Settings view, which refuses the toggle on vision models);
    # switch_on_request lists every installed model in /v1/models and loads the
    # one a request names.
    cfg["lazy_load"] = True
    cfg["switch_on_request"] = True
    with open(sel, "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=1)
    warn("lazy_load + switch_on_request -> %s (nothing loads until the first request)" % sel)

print(sel)
PYEOF
) || exit 1

echo "polystrata: serving $CFG on ${HOST}:${PORT}"
exec .venv/bin/python serve/server.py --engine strata --config "$CFG" --port "$PORT"
