#!/usr/bin/env bash
# Checks that workflow actions are pinned to commit SHAs. Tests the release script's cask,
# appcast and preconditions, the entitlements check, the timing step's load gate, the engine
# build lock, the hook that blocks glob deletes in the temp folders, the line width check, the
# competitor names check (#89) and the decode isolation checks (#156),
# checks dependency licenses and that the fuzz crate's lockfile is current, checks both
# lockfiles (Cargo.lock and engine/fuzz/Cargo.lock) against the RustSec advisories, bans and
# sources in deny.toml, builds the engine and the app, runs Rust and Swift tests, proves that a
# badly signed update is rejected, runs the integration tests against the real decoder helper,
# and checks entitlements. Last, the Timing step runs the tests that depend on a budget or
# timeout, once the machine is not busy (scripts/timing-step.sh; SCRUNCH_SKIP_TIMING=1 skips it).
#
# Every step runs, even after one fails. The summary at the end lists each step's result; the
# exit status is non-zero if any step failed, or if the machine was too busy to time.
#
# The advisories step needs network: cargo-deny fetches the RustSec advisory database from
# GitHub, and the step fails, saying so, when it cannot.
set -uo pipefail
cd "$(dirname "$0")/.." || exit
# Build output goes under $SCRUNCH_BUILD_ROOT, outside the checkout (#195).
source scripts/build-dir.sh
build_root_mark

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
# The timing suites of the integration target, run in the Timing step only. As in the Swift
# package, a Swift timing test lives in a suite whose name ends in TimingTests; xcodebuild
# selects by name only, so the suites are found here, in the files and with the pattern
# scripts/check-timing-tests.sh checks every such suite against.
skip_timing=()
timing_suites=()
while IFS= read -r suite; do
  skip_timing+=("-skip-testing:ScrunchIntegrationTests/$suite")
  timing_suites+=("$suite")
done < <(git ls-files -z 'app/IntegrationTests/*.swift' | xargs -0 grep -ohE '^(@[^ ]+ )*struct [A-Za-z0-9_]+TimingTests' | awk '{print $NF}')
app="$SCRUNCH_BUILD_ROOT/DerivedData/Build/Products/Debug/Scrunch.app"

app_build() {
  (cd app && xcodegen generate --quiet) &&
    xcodebuild "${project[@]}" -derivedDataPath "$SCRUNCH_BUILD_ROOT/DerivedData" -quiet build
}

# A separate build: building for testing adds test-only entitlements, such as read access to
# the whole disk, that the entitlements check must not see.
# The run writes a result bundle; on a failure, the failing tests and their messages are
# printed from it, as -quiet lists failing Swift Testing tests as blank lines.
integration_tests() {
  local bundle="$SCRUNCH_BUILD_ROOT/IntegrationTests.xcresult" status=0
  rm -rf "$bundle"
  xcodebuild "${project[@]}" -derivedDataPath "$SCRUNCH_BUILD_ROOT/DerivedDataTests" -quiet test \
    -resultBundlePath "$bundle" ${skip_timing[@]+"${skip_timing[@]}"} || status=$?
  if ((status != 0)); then scripts/xcresult-failures.sh "$bundle"; fi
  return "$status"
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

# Every action in .github/workflows is pinned to a commit SHA, and the check catches one that
# is not: a workflow with a tag, a branch and a SHA with no version comment must fail.
pinned_actions() {
  scripts/check-pinned-actions.sh || return
  local dir out status=0
  dir="$(mktemp -d)"
  printf '%s\n' 'jobs:' '  a:' '    steps:' \
    '      - uses: actions/checkout@v4' \
    '      - uses: actions/setup-node@main' \
    '      - uses: actions/cache@0123456789abcdef0123456789abcdef01234567' \
    '      - uses: ./local-action' >"$dir/bad.yml"
  if out="$(scripts/check-pinned-actions.sh "$dir/bad.yml" 2>&1)" \
    || [[ "$(grep -c "not pinned" <<<"$out")" != 3 ]]; then
    echo "FAIL: check-pinned-actions.sh did not catch exactly the 3 unpinned actions:"
    echo "$out"
    status=1
  else
    echo "pinned actions check catches unpinned actions: ok"
  fi
  rm -rf "$dir"
  return "$status"
}

# Checks a lockfile against the RustSec advisories (an unmaintained or yanked crate fails too,
# unless deny.toml ignores its advisory), and the bans and sources in deny.toml. The database
# is fetched first, so a network failure is reported as one and never passes silently.
# advisories [--manifest-path <Cargo.toml>] [check option...]: the manifest whose lockfile is
# checked (default: the root workspace), then options for cargo deny check, such as --allow.
advisories() {
  local manifest=()
  if [[ "${1:-}" == --manifest-path ]]; then
    manifest=("$1" "$2")
    shift 2
  fi
  # check fetches the database again; fetching first is what gives a clear message offline.
  if ! cargo deny fetch db; then
    echo "FAIL: could not fetch the RustSec advisory database from GitHub;" \
      "this step needs network (see the error above)." >&2
    return 1
  fi
  cargo deny --locked ${manifest[@]+"${manifest[@]}"} check "$@" advisories bans sources
}

# Waits for the load to drop, then runs each group of timing tests, once more if it fails.
# Rust timing tests are #[ignore = "timing"] and named timing_ (scripts/check-timing-tests.sh
# enforces both); a Swift timing test lives in a suite whose name ends in TimingTests.
timing() {
  local log status=0 line integration_timing="true"
  # With no timing suite, -only-testing would select nothing and xcodebuild would run them all.
  # The command holds no path: the script finds the build root itself (#195).
  if ((${#timing_suites[@]})); then
    printf -v integration_timing '%q ' scripts/integration-timing-tests.sh "${timing_suites[@]}"
  fi
  log="$(mktemp)"
  scripts/timing-step.sh \
    "cargo test --locked --workspace --all-targets --no-fail-fast -- --ignored timing_" \
    'swift test --package-path app --scratch-path "$SCRUNCH_BUILD_ROOT/swiftpm" --filter TimingTests --no-parallel' \
    "$integration_timing" \
    | tee "$log" || status=$?
  line="$(scripts/timing-summary.sh "$status" "$log")" || failed=1
  results+=("$line")
  rm -f "$log"
}

step "Release script (cask rendering, the appcast check, preconditions, what gets signed and the signature check)" scripts/release/test-release.sh
step "Entitlements check (fake apps: the app's allowlist, network only in Sparkle's downloader, signed mode)" scripts/test-check-entitlements.sh
step "Timing step scripts (load gate, retry, summary and Rust test names)" scripts/test-timing-step.sh
step "CI wait script (waits for the run of the pushed head, not the latest run)" scripts/test-wait-for-ci.sh
step "Build root helper (one root per checkout, outside it; SCRUNCH_BUILD_ROOT wins)" scripts/test-build-dir.sh
step "Fuzz script (every target runs when one fails; failed targets named, non-zero exit; cargo is a stub)" scripts/test-fuzz.sh
step "Integration timing command (a build root with a space; xcodebuild is a stub)" scripts/test-integration-timing.sh
step "Build root cleanup (this checkout's root; --merged deletes gone and merged checkouts' roots)" scripts/test-clean-build.sh
step "Engine build lock (concurrent runs wait and reuse; stale locks are taken over)" scripts/test-engine-lock.sh
step "Temp glob delete hook (rm with a glob in /tmp or \$TMPDIR is blocked, outside a scratchpad)" scripts/test-block-tmp-glob-rm.sh
step "Line width check (long comment and doc lines a branch adds fail; code, URLs, tables and fenced code pass)" scripts/test-check-line-width.sh
step "Competitor names check (a tracked file with a name fails, in any case and inside words; untracked and binary files pass)" scripts/test-check-competitor-names.sh
step "Decode isolation checks (fake apps and source trees: decoding outside the helper fails)" scripts/test-decode-isolation.sh
step "No Swift code outside the decoder helper decodes image, PDF or video bytes" scripts/check-decode-sources.sh
step "Workflow actions are pinned to commit SHAs" pinned_actions
step "Timing test names (Rust tests, integration suites)" scripts/check-timing-tests.sh
step "Licenses" cargo deny --locked check licenses
step "Fuzz crate lockfile is current" scripts/check-fuzz-lockfile.sh
step "Advisories, bans and sources (Cargo.lock; needs network)" advisories
# basic-toml is in the fuzz lockfile but not in its resolved graph, so that ignore in deny.toml
# is not hit there.
step "Advisories, bans and sources (engine/fuzz/Cargo.lock; needs network)" \
  advisories --manifest-path engine/fuzz/Cargo.toml --allow advisory-not-detected
step "Rust tests (includes replaying the fuzz corpus; timing tests run last)" cargo test --locked --workspace
step "Engine for Swift" scripts/build-engine.sh
step "Swift tests (timing tests run last)" swift test --package-path app \
  --scratch-path "$SCRUNCH_BUILD_ROOT/swiftpm" --skip TimingTests
step "App build" app_build
step "Sparkle rejects unsigned and badly signed updates (throwaway key, no keychain)" scripts/release/test-update-signature.sh
step "Integration tests (inside Scrunch.app, against the real decoder helper)" integration_tests
step "Entitlements" entitlements
step "The app does not link the engine or import a decoder; only the decoder helper does" engine_isolation
echo "==> Timing (tests that depend on a budget or timeout, when the machine is not busy)"
timing

echo
echo "==> Summary"
printf '%s\n' "${results[@]}"
if [[ -d "$app" ]]; then
  echo "Debug app: $app"
fi
if ((failed)); then
  echo "Some steps failed."
  exit 1
fi
echo "All tests passed."
