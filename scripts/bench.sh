#!/usr/bin/env bash
# Benchmarks Scrunch against Clop and Squish on the engine fixtures and writes
# docs/benchmarks/<today>.md and .json. See bench/README.md for installing the other apps.
#
#   SQUISH=/path/to/squish scripts/bench.sh [--allow-missing]
#
# CLOP is Clop's CLI (default: the one inside /Applications/Clop.app). Clop's CLI needs the app
# running. This script never starts Clop and never changes its settings: start Clop yourself,
# with its clipboard optimiser and automatic optimisations (watch paths) turned off. The run
# stops when Clop or Squish is missing or Clop is not ready; --allow-missing writes the report
# anyway, with the missing apps as "not measured".
set -euo pipefail
cd "$(dirname "$0")/.."
# Cargo builds into $CARGO_TARGET_DIR, outside the checkout (#195).
source scripts/build-dir.sh
build_root_mark

export MACOSX_DEPLOYMENT_TARGET=26.0
cargo build --locked --release -p scrunch-bench

if [[ -n "${SQUISH:-}" && -d "$(dirname "$SQUISH")" ]]; then
  SQUISH_COMMIT="$(git -C "$(dirname "$SQUISH")" rev-parse --short HEAD 2>/dev/null || true)"
  export SQUISH_COMMIT
fi

"$CARGO_TARGET_DIR/release/scrunch-bench" run docs/benchmarks "$(date +%F)" "$@"
