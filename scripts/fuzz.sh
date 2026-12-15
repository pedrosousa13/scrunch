#!/usr/bin/env bash
# Fuzzes the engine's untrusted-input entry points (decode and optimize) with cargo-fuzz: the
# untrusted_input target, then gif_input, GIF input only (#131), then audio_input, sound input
# only (#139), then pdf_input, PDF input through Ghostscript (#134), each for the given time. A
# failing target does not stop the others: the script runs them all, then names the ones that
# failed and exits non-zero (#249).
# Usage: scripts/fuzz.sh [seconds]   (default 60, per target)
# Needs the nightly toolchain and cargo-fuzz:
#   rustup toolchain install nightly --profile minimal && cargo install cargo-fuzz --locked
# Seeds come from engine/fuzz/corpus/<target> (committed). New inputs go to
# engine/fuzz/local-corpus/<target> and crashes to engine/fuzz/artifacts (both ignored by git). The
# fuzz build goes under the build root ($SCRUNCH_BUILD_ROOT, outside the checkout, #195); the corpus
# stays in the checkout, so scripts/clean-build.sh does not delete it.
# Copy a crash into the committed corpus once it is fixed, so scripts/test.sh replays it.
# engine/fuzz/Cargo.lock is committed and must not change in a normal run. cargo fuzz run
# (cargo-fuzz 0.13.2) has no --locked flag, so the script first checks the lockfile with
# scripts/check-fuzz-lockfile.sh and stops if it is stale; scripts/test.sh runs it too.
set -euo pipefail
source "$(dirname "$0")/build-dir.sh"
build_root_mark
cd "$(dirname "$0")/../engine"

seconds="${1:-60}"
../scripts/check-fuzz-lockfile.sh
# LeakSanitizer stops on the one rav1d leak in fuzz/lsan-suppressions.txt (#239) unless it is
# suppressed. A suppression matches function names, so the leak report must be symbolized: use
# llvm-symbolizer from PATH, or else the newest versioned one (as on Ubuntu, llvm-symbolizer-21).
export LSAN_OPTIONS="suppressions=$PWD/fuzz/lsan-suppressions.txt${LSAN_OPTIONS:+:$LSAN_OPTIONS}"
if [[ -z "${ASAN_SYMBOLIZER_PATH:-}" ]] && ! command -v llvm-symbolizer >/dev/null; then
  symbolizer="$(compgen -c llvm-symbolizer- | sort -t- -k3 -n | tail -n 1 || true)"
  if [[ -n "$symbolizer" ]]; then
    export ASAN_SYMBOLIZER_PATH="$(command -v "$symbolizer")"
  fi
fi
failed=()
for target in untrusted_input gif_input audio_input pdf_input; do
  corpus="fuzz/local-corpus/$target"
  mkdir -p "$corpus"
  # -timeout matches the app's per-request timeout; -rss_limit_mb stays above MAX_PIXELS as RGBA.
  cargo +nightly fuzz run --target-dir "$SCRUNCH_BUILD_ROOT/fuzz/target" "$target" \
    "$corpus" "fuzz/corpus/$target" -- \
    -max_total_time="$seconds" -timeout=5 -rss_limit_mb=4096 || failed+=("$target")
done
if ((${#failed[@]})); then
  echo "fuzz.sh: these targets failed: ${failed[*]}" >&2
  exit 1
fi
