#!/usr/bin/env bash
# Builds the Rust engine and packages it for Swift:
#   app/Frameworks/ScrunchEngineFFI.xcframework  (static library + C header)
#   app/Sources/ScrunchEngine/scrunch_engine.swift  (UniFFI-generated binding)
#
# One run at a time (#8): typecheck.sh, test.sh and release.sh all call this script, and two
# runs at once would rewrite app/Frameworks under each other. A run takes the lock directory
# build/.engine.lock (with its PID inside) and removes it on exit. A second run waits for it,
# then reuses the build the first one just finished; if that build failed, it builds again.
# A lock whose PID is no longer running, as after a kill -9, is taken over.
#
# Settings: SCRUNCH_ENGINE_LOCK_TIMEOUT (seconds to wait for the lock, default 1800),
# SCRUNCH_ENGINE_LOCK_POLL (seconds between checks, default 1). For scripts/test-engine-lock.sh:
# SCRUNCH_ENGINE_LOCK (the lock directory) and SCRUNCH_ENGINE_BUILD_CMD (a stand-in build).
set -euo pipefail
cd "$(dirname "$0")/.."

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
  cargo build --release -p scrunch-engine -p uniffi-bindgen

  local gen=target/uniffi-swift
  rm -rf "$gen" && mkdir -p "$gen/headers"
  target/release/uniffi-bindgen generate \
    --library target/release/libscrunch_engine.dylib \
    --language swift --out-dir "$gen"
  mv "$gen/scrunch_engineFFI.h" "$gen/headers/"
  mv "$gen/scrunch_engineFFI.modulemap" "$gen/headers/module.modulemap"

  mkdir -p app/Sources/ScrunchEngine app/Frameworks
  cp "$gen/scrunch_engine.swift" app/Sources/ScrunchEngine/
  rm -rf app/Frameworks/ScrunchEngineFFI.xcframework
  xcodebuild -create-xcframework \
    -library target/release/libscrunch_engine.a -headers "$gen/headers" \
    -output app/Frameworks/ScrunchEngineFFI.xcframework >/dev/null
}

lock="${SCRUNCH_ENGINE_LOCK:-build/.engine.lock}"
# Written by each run whose build succeeds; a waiting run that sees it change reuses that build.
done_file="$lock.done"
timeout="${SCRUNCH_ENGINE_LOCK_TIMEOUT:-1800}"
poll="${SCRUNCH_ENGINE_LOCK_POLL:-1}"
mkdir -p "$(dirname "$lock")"

holder() { cat "$lock/pid" 2>/dev/null || true; }
running() { ps -p "$1" >/dev/null 2>&1; }

release() {
  if [[ "$(holder)" == "$$" ]]; then rm -rf "$lock"; fi
}

# Takes the lock, waiting while a live run holds it. Sets $waited to the PID it waited for.
acquire() {
  local pid start=$SECONDS no_pid=""
  waited=""
  until mkdir "$lock" 2>/dev/null; do
    pid="$(holder)"
    if [[ -z "$pid" ]]; then
      # The holder writes its PID just after mkdir; a lock that stays without one was left by
      # a run killed in between.
      if [[ -z "$no_pid" ]]; then
        no_pid=$SECONDS
      elif ((SECONDS - no_pid >= 3)); then
        echo "Taking over the engine build lock $lock: it has no PID." >&2
        rm -rf "$lock"
      fi
    elif ! running "$pid"; then
      echo "Taking over the engine build lock $lock from PID $pid, which is no longer running." >&2
      # Only if no other run took it over in the meantime.
      if [[ "$(holder)" == "$pid" ]]; then rm -rf "$lock"; fi
    else
      no_pid=""
      if [[ "$waited" != "$pid" ]]; then
        echo "Waiting for PID $pid, which is building the engine (lock: $lock)." >&2
        waited="$pid"
      fi
      if ((SECONDS - start >= timeout)); then
        echo "Timed out after ${timeout} s waiting for the engine build lock $lock, held by PID $pid." >&2
        echo "If PID $pid is stuck, stop it; its lock is taken over once it is gone." >&2
        exit 1
      fi
    fi
    sleep "$poll"
  done
  echo "$$" >"$lock/pid"
}

trap release EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

before="$(cat "$done_file" 2>/dev/null || true)"
acquire
after="$(cat "$done_file" 2>/dev/null || true)"
if [[ -n "$waited" && -n "$after" && "$after" != "$before" ]]; then
  echo "Reusing the engine build PID $waited just finished."
  exit 0
fi

if [[ -n "${SCRUNCH_ENGINE_BUILD_CMD:-}" ]]; then
  bash -c "$SCRUNCH_ENGINE_BUILD_CMD"
else
  build
fi
echo "$$ $(date +%s) $RANDOM" >"$done_file"
