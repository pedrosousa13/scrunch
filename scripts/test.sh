#!/usr/bin/env bash
# Tests the release script's cask and preconditions and the timing step's load gate, checks
# dependency licenses, builds the engine and the app, runs Rust and Swift tests, runs the
# integration tests against the real decoder helper, and checks entitlements. Last, the Timing
# step runs the tests that assert on wall-clock time, once the machine is not busy
# (scripts/timing-step.sh; SCRUNCH_SKIP_TIMING=1 skips it).
#
# Every step runs, even after one fails. The summary at the end lists each step's result; the
# exit status is non-zero if any step failed, or if the machine stayed too busy to time.
set -uo pipefail
cd "$(dirname "$0")/.." || exit

if ! command -v cargo-deny >/dev/null; then
  echo "cargo-deny is missing. Install it with: cargo install cargo-deny --locked" >&2
  exit 1
fi

results=()
failed=0

# step <name> <command...>: runs the command and records its result.
step() {
  local name="$1" status=0
  shift
  echo "==> $name"
  "$@" || status=$?
  if ((status == 0)); then
    results+=("ok       $name")
  else
    results+=("FAILED   $name (exit $status)")
    failed=1
  fi
}

project=(-project app/Scrunch.xcodeproj -scheme Scrunch -configuration Debug)
# The timing tests of the integration target: run in the Timing step only.
integration_timing=ScrunchIntegrationTests/DecoderHelperTimingTests
app=build/DerivedData/Build/Products/Debug/Scrunch.app

app_build() {
  (cd app && xcodegen generate --quiet) &&
    xcodebuild "${project[@]}" -derivedDataPath build/DerivedData -quiet build
}

# A separate build: building for testing adds test-only entitlements, such as read access to
# the whole disk, that the entitlements check must not see.
integration_tests() {
  xcodebuild "${project[@]}" -derivedDataPath build/DerivedDataTests -quiet test \
    "-skip-testing:$integration_timing"
}

entitlements() {
  scripts/check-entitlements.sh && scripts/check-entitlements.sh "$app"
}

engine_isolation() {
  scripts/check-engine-isolation.sh "$app" || return
  # The check must also catch a leak: an app with the engine linked outside the helper fails.
  local leak out status=0
  leak="$(mktemp -d)"
  mkdir -p "$leak/Leaky.app/Contents/MacOS"
  cp "$app/Contents/XPCServices/ScrunchDecoder.xpc/Contents/MacOS/ScrunchDecoder" "$leak/Leaky.app/Contents/MacOS/"
  if out="$(scripts/check-engine-isolation.sh "$leak/Leaky.app")" \
    || ! grep -q "engine symbols found outside the decoder helper" <<<"$out"; then
    echo "FAIL: check-engine-isolation.sh did not catch an app that links the engine"
    status=1
  else
    echo "engine isolation check catches a leak: ok"
  fi
  rm -rf "$leak"
  return "$status"
}

# Waits for the load to drop, then runs each group of timing tests, once more if it fails. The
# result is the last line timing-step.sh prints.
timing() {
  local log status=0 result
  log="$(mktemp)"
  scripts/timing-step.sh \
    "cargo test -p scrunch-engine --test time_budget -- --ignored" \
    "swift test --package-path app --filter TimingTests --no-parallel" \
    "xcodebuild ${project[*]} -derivedDataPath build/DerivedDataTests -quiet test -only-testing:$integration_timing" \
    | tee "$log" || status=$?
  result="$(tail -1 "$log")"
  rm -f "$log"
  case "$result" in
    "Timing: skipped (CI)") results+=("SKIPPED  $result") ;;
    "Timing: skipped: machine busy"*) results+=("BUSY     $result"); failed=1 ;;
    *)
      if ((status == 0)); then results+=("ok       $result"); else results+=("FAILED   $result"); failed=1; fi
      ;;
  esac
}

step "Release script (cask rendering and preconditions)" scripts/release/test-release.sh
step "Timing step script (load gate and retry)" scripts/test-timing-step.sh
step "Licenses" cargo deny check licenses
step "Rust tests (includes replaying the fuzz corpus; timing tests run last)" cargo test --workspace
step "Engine for Swift" scripts/build-engine.sh
step "Swift tests (timing tests run last)" swift test --package-path app --skip TimingTests
step "App build" app_build
step "Integration tests (inside Scrunch.app, against the real decoder helper)" integration_tests
step "Entitlements" entitlements
step "The app does not link the engine; only the decoder helper does" engine_isolation
echo "==> Timing (tests that assert on wall-clock time, when the machine is not busy)"
timing

echo
echo "==> Summary"
printf '%s\n' "${results[@]}"
if ((failed)); then
  echo "Some steps failed."
  exit 1
fi
echo "All tests passed."
