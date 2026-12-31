#!/bin/sh
# Regenerate this repository's patches against a new upstream tag; see patches/README.md.
# Usage: scripts/refresh-patches.sh <upstream tag> [workdir]
# On success the two decensor patches are rewritten in place and verified on a fresh clone
# exactly like the image build verifies them.  On a conflict nothing is rewritten: exit 1,
# and $workdir/up keeps the tree for hand-editing (git apply --3way there, then re-run).
set -eu
TAG=${1:?usage: refresh-patches.sh <upstream tag> [workdir]}
REPO=$(cd "$(dirname "$0")/.." && pwd)
WORK=${2:-$(mktemp -d "${TMPDIR:-/tmp}/polystrata-upgrade.XXXXXX")}
CORE="docs/DECENSOR.md docs/decensor-prompts.example.yaml engine/include/strata/kernels/cvec.hpp \
engine/src/kernels/cuda/cvec.cu engine/src/poly/decensor_tool.hpp engine/src/poly/engine.cpp \
engine/src/poly/engine.hpp engine/src/poly/cli_options.cpp engine/src/poly/runtime.hpp \
terminal/serve/server_parts/launcher.py terminal/tools/decensor.py"
HOOKS="engine/src/poly/qwen4.cpp engine/src/poly/qwen35.cpp"
rm -rf "$WORK"
mkdir -p "$WORK"
git -c advice.detachedHead=false clone --depth 1 --branch "$TAG" \
  https://github.com/simplexai-labs/PolyStrata.git "$WORK/up"
cd "$WORK/up"
git apply "$REPO/patches/api-monitor-durable.patch" || {
  echo "CONFLICT: api-monitor-durable.patch does not apply to $TAG" >&2; exit 1; }
git add -A
git -c user.email=refresh@local -c user.name=refresh commit -qm "base: upstream + api-monitor-durable"
for p in decensor-core decensor-hooks; do
  if ! git apply "$REPO/patches/$p.patch"; then
    echo "CONFLICT: $p.patch does not apply to $TAG." >&2
    echo "Hand-resolve (git apply --3way $REPO/patches/$p.patch) in $WORK/up, then re-run; nothing was rewritten." >&2
    exit 1
  fi
  git add -A
done
git diff --cached --binary HEAD -- $CORE > "$WORK/decensor-core.patch"
git diff --cached --binary HEAD -- $HOOKS > "$WORK/decensor-hooks.patch"
git -c advice.detachedHead=false clone --depth 1 --branch "$TAG" \
  https://github.com/simplexai-labs/PolyStrata.git "$WORK/verify"
cd "$WORK/verify"
git apply "$REPO/patches/api-monitor-durable.patch"
git apply "$WORK/decensor-core.patch"
git apply "$WORK/decensor-hooks.patch"
git apply --reverse --check "$REPO/patches/api-monitor-durable.patch" || { echo "VERIFY FAILED: api-monitor-durable" >&2; exit 1; }
git apply --reverse --check "$WORK/decensor-core.patch" || { echo "VERIFY FAILED: decensor-core" >&2; exit 1; }
git apply --reverse --check "$WORK/decensor-hooks.patch" || { echo "VERIFY FAILED: decensor-hooks" >&2; exit 1; }
python3 -m py_compile terminal/serve/server.py terminal/tools/decensor.py
cp "$WORK/decensor-core.patch" "$REPO/patches/decensor-core.patch"
cp "$WORK/decensor-hooks.patch" "$REPO/patches/decensor-hooks.patch"
echo "refresh-patches: $TAG ok; both decensor patches rewritten and verified (workdir $WORK)"
