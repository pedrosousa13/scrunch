#!/usr/bin/env bash
# Benchmarks Scrunch against Competitor A and Competitor B on the engine fixtures and writes
# docs/benchmarks/<today>.md and .json. See bench/README.md for installing the other apps.
#
#   COMPETITOR_B=/path/to/competitor-b scripts/bench.sh [--allow-missing]
#
# COMPETITOR_A is Competitor A's CLI (default: the one inside /Applications/<app>.app). Competitor A's CLI needs the app
# running. This script never starts Competitor A and never changes its settings: start Competitor A yourself,
# with its clipboard optimiser and automatic optimisations (watch paths) turned off. The run
# stops when Competitor A or Competitor B is missing or Competitor A is not ready; --allow-missing writes the report
# anyway, with the missing apps as "not measured".
set -euo pipefail
cd "$(dirname "$0")/.."
# Cargo builds into $CARGO_TARGET_DIR, outside the checkout (#195).
source scripts/build-dir.sh
build_root_mark

export MACOSX_DEPLOYMENT_TARGET=26.0
cargo build --locked --release -p scrunch-bench

if [[ -n "${COMPETITOR_B:-}" && -d "$(dirname "$COMPETITOR_B")" ]]; then
  COMPETITOR_B_COMMIT="$(git -C "$(dirname "$COMPETITOR_B")" rev-parse --short HEAD 2>/dev/null || true)"
  export COMPETITOR_B_COMMIT
fi

"$CARGO_TARGET_DIR/release/scrunch-bench" run docs/benchmarks "$(date +%F)" "$@"
