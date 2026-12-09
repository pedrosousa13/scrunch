#!/usr/bin/env bash
# Benchmarks Scrunch against two competitors, competitor A and competitor B, on the engine
# fixtures and writes docs/benchmarks/<today>.md and .json. See bench/README.md for installing
# the competitors.
#
#   scripts/bench.sh [--allow-missing]
#   scripts/bench.sh --help
#
# COMPETITOR_A is the path of competitor A's CLI, inside its app bundle; COMPETITOR_B is the path
# of competitor B's CLI. The script reads them from bench/competitors.env when that file exists
# (it is not tracked, so the real names stay out of the repository); the file only sets those
# that the environment does not set. Competitor A's CLI needs the app running. This script never
# starts competitor A and never changes its settings: start it yourself, with its clipboard
# optimiser and automatic optimisations (watch paths) turned off. The run stops when a competitor is
# missing or competitor A is not ready; --allow-missing writes the report anyway, with the
# missing apps as "not measured".
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ "${1:-}" == -h || "${1:-}" == --help ]]; then
  sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p;}' "$0"
  exit 0
fi

# Cargo builds into $CARGO_TARGET_DIR, outside the checkout (#195).
source scripts/build-dir.sh
build_root_mark

# The environment wins: keep what it sets, and let the file fill in the rest.
if [[ -f bench/competitors.env ]]; then
  keep=()
  for name in COMPETITOR_A COMPETITOR_B; do
    if [[ -n "${!name+set}" ]]; then keep+=("$name=${!name}"); fi
  done
  set -a
  source bench/competitors.env
  set +a
  for setting in ${keep[@]+"${keep[@]}"}; do export "$setting"; done
fi

export MACOSX_DEPLOYMENT_TARGET=26.0
cargo build --locked --release -p scrunch-bench

if [[ -n "${COMPETITOR_B:-}" && -d "$(dirname "$COMPETITOR_B")" ]]; then
  COMPETITOR_B_COMMIT="$(git -C "$(dirname "$COMPETITOR_B")" rev-parse --short HEAD 2>/dev/null || true)"
  export COMPETITOR_B_COMMIT
fi

"$CARGO_TARGET_DIR/release/scrunch-bench" run docs/benchmarks "$(date +%F)" "$@"
