#!/usr/bin/env bash
# Builds the Rust engine and packages it for Swift:
#   app/Frameworks/ScrunchEngineFFI.xcframework  (static library + C header)
#   app/Sources/ScrunchEngine/scrunch_engine.swift  (UniFFI-generated binding)
#
# One run at a time (#8): typecheck.sh, test.sh and release.sh all call this script, and two
# runs at once would rewrite app/Frameworks under each other. A run takes the lock directory
# $SCRUNCH_BUILD_ROOT/.engine.lock (with its PID inside) and removes it on exit. A second run
# waits for it, then reuses the build the first one just finished; if that build failed, it
# builds again.
# A lock whose PID is no longer running, as after a kill -9, is taken over.
#
# Settings: SCRUNCH_ENGINE_LOCK_TIMEOUT (seconds to wait for the lock, default 1800),
# SCRUNCH_ENGINE_LOCK_POLL (seconds between checks, default 1). For scripts/test-engine-lock.sh:
# SCRUNCH_ENGINE_LOCK (the lock directory) and SCRUNCH_ENGINE_BUILD_CMD (a stand-in build).
set -euo pipefail
cd "$(dirname "$0")/.."
# Cargo builds into $CARGO_TARGET_DIR, under $SCRUNCH_BUILD_ROOT, outside the checkout (#195).
source scripts/build-dir.sh
build_root_mark

build() {
  if ! command -v cmake >/dev/null; then
    echo "cmake is missing; the engine builds jpegli (libjxl) with it. Install it with: brew install cmake" >&2
    exit 1
  fi
  if ! [[ -f engine/third_party/libjxl/lib/jpegli/encode.cc ]]; then
    echo "The engine's C++ sources are missing. Run: git submodule update --init --depth 1" >&2
    exit 1
  fi

  export MACOSX_DEPLOYMENT_TARGET=26.0
  cargo build --locked --release -p scrunch-engine -p uniffi-bindgen

  local gen="$CARGO_TARGET_DIR/uniffi-swift"
  rm -rf "$gen" && mkdir -p "$gen/headers"
  "$CARGO_TARGET_DIR/release/uniffi-bindgen" generate \
    --library "$CARGO_TARGET_DIR/release/libscrunch_engine.dylib" \
    --language swift --out-dir "$gen"
  mv "$gen/scrunch_engineFFI.h" "$gen/headers/"
  mv "$gen/scrunch_engineFFI.modulemap" "$gen/headers/module.modulemap"

  mkdir -p app/Sources/ScrunchEngine app/Frameworks
  cp "$gen/scrunch_engine.swift" app/Sources/ScrunchEngine/
  rm -rf app/Frameworks/ScrunchEngineFFI.xcframework
  xcodebuild -create-xcframework \
    -library "$CARGO_TARGET_DIR/release/libscrunch_engine.a" -headers "$gen/headers" \
    -output app/Frameworks/ScrunchEngineFFI.xcframework >/dev/null
}

lock="${SCRUNCH_ENGINE_LOCK:-$SCRUNCH_BUILD_ROOT/.engine.lock}"
# The token of the last build, written when it succeeds and removed when the next one starts.
# So it exists only while the latest build succeeded; a waiting run that finds a token it did
# not see before reuses that build.
done_file="$lock.done"
timeout="${SCRUNCH_ENGINE_LOCK_TIMEOUT:-1800}"
poll="${SCRUNCH_ENGINE_LOCK_POLL:-1}"
mkdir -p "$(dirname "$lock")"

# rename(2), which mv does not give for directories: it fails if <to> is a directory that is not
# empty, where mv would move <from> into it.
rename() { perl -e 'rename($ARGV[0], $ARGV[1]) or exit 1' "$1" "$2"; }
running() { ps -p "$1" >/dev/null 2>&1; }
# remove <dir>: deletes a lock directory, if it exists. It is renamed away first: rm -rf deletes
# the pid file before the directory, and in between another run's take could rename its own
# lock into the empty directory's place, which the rm then fails to delete (#182).
remove() {
  rm -rf "$1.gone.$$"
  if rename "$1" "$1.gone.$$"; then rm -rf "$1.gone.$$"; fi
}
# pid_in <dir>: the PID recorded in a lock directory, or nothing.
pid_in() { cat "$1/pid" 2>/dev/null || true; }
holder() { pid_in "$lock"; }

# take <dir>: creates the lock directory <dir> with this run's PID inside, or fails if it
# exists. The directory is written in full first, then renamed into place, so a lock never
# exists without its PID; and as a lock is never empty, the rename fails if one exists.
take() {
  rm -rf "$1.new.$$"
  mkdir "$1.new.$$"
  echo "$$" >"$1.new.$$/pid"
  if rename "$1.new.$$" "$1"; then return 0; fi
  rm -rf "$1.new.$$"
  return 1
}

# Removes the lock of a PID that is no longer running. Takeovers go one at a time, under
# $lock.takeover, and each checks the PID again under it: the lock can then only have changed
# by its holder removing it, so no run removes a lock another run has just taken. A takeover
# lock whose PID is gone (a run killed in those few instructions) is removed as it is.
take_over() {
  local dead="$1" pid
  if ! take "$lock.takeover"; then
    pid="$(pid_in "$lock.takeover")"
    if [[ -n "$pid" ]] && ! running "$pid"; then remove "$lock.takeover"; fi
    return 0
  fi
  if [[ "$(holder)" == "$dead" ]]; then
    remove "$lock"
    echo "Took over the engine build lock $lock from PID $dead, which is no longer running." >&2
  fi
  remove "$lock.takeover"
}

release() {
  if [[ "$(pid_in "$lock.takeover")" == "$$" ]]; then remove "$lock.takeover"; fi
  if [[ "$(holder)" == "$$" ]]; then remove "$lock"; fi
  rm -rf "$lock.new.$$" "$lock.takeover.new.$$" "$lock.gone.$$" "$lock.takeover.gone.$$"
}

# Takes the lock, waiting while a live run holds it. Sets $waited to the PID it waited for.
acquire() {
  local pid start=$SECONDS
  waited=""
  until take "$lock"; do
    pid="$(holder)"
    if [[ -n "$pid" ]] && ! running "$pid"; then
      take_over "$pid"
      continue
    fi
    if [[ "$waited" != "${pid:-?}" ]]; then
      echo "Waiting for PID ${pid:-?}, which is building the engine (lock: $lock)." >&2
      waited="${pid:-?}"
    fi
    if ((SECONDS - start >= timeout)); then
      echo "Timed out after ${timeout} s waiting for the engine build lock $lock, held by PID ${pid:-?}." >&2
      echo "If PID ${pid:-?} is stuck, stop it; its lock is taken over once it is gone." >&2
      exit 1
    fi
    sleep "$poll"
  done
}

trap release EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

before="$(cat "$done_file" 2>/dev/null || true)"
acquire
after="$(cat "$done_file" 2>/dev/null || true)"
if [[ -n "$waited" && -n "$after" && "$after" != "$before" ]]; then
  echo "Reusing the engine build PID ${after%% *} just finished."
  exit 0
fi

rm -f "$done_file"
if [[ -n "${SCRUNCH_ENGINE_BUILD_CMD:-}" ]]; then
  bash -c "$SCRUNCH_ENGINE_BUILD_CMD"
else
  build
fi
echo "$$ $(date +%s) $RANDOM$RANDOM" >"$done_file"
