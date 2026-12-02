#!/usr/bin/env bash
# Fuzzes the engine's untrusted-input entry points (decode and optimize) with cargo-fuzz.
# Usage: scripts/fuzz.sh [seconds]   (default 60)
# Needs the nightly toolchain and cargo-fuzz:
#   rustup toolchain install nightly --profile minimal && cargo install cargo-fuzz --locked
# Seeds come from engine/fuzz/corpus/untrusted_input (committed). New inputs go to
# engine/fuzz/target/corpus and crashes to engine/fuzz/artifacts (both ignored by git).
# Copy a crash into the committed corpus once it is fixed, so scripts/test.sh replays it.
# engine/fuzz/Cargo.lock is committed and must not change in a normal run. cargo fuzz run
# (cargo-fuzz 0.13.2) has no --locked flag, so the script first checks the lockfile with
# cargo metadata --locked and stops if it is stale; scripts/test.sh runs the same check.
set -euo pipefail
cd "$(dirname "$0")/../engine"

seconds="${1:-60}"
if ! cargo metadata --locked --format-version 1 --manifest-path fuzz/Cargo.toml >/dev/null; then
  echo "engine/fuzz/Cargo.lock is stale; refresh it as the fuzz lockfile step in scripts/test.sh says." >&2
  exit 1
fi
mkdir -p fuzz/target/corpus
# -timeout matches the app's per-request timeout; -rss_limit_mb stays above MAX_PIXELS as RGBA.
cargo +nightly fuzz run untrusted_input fuzz/target/corpus fuzz/corpus/untrusted_input -- \
  -max_total_time="$seconds" -timeout=5 -rss_limit_mb=4096
