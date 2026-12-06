#!/usr/bin/env bash
# Runs the given timing suites of the integration target, for the Timing step of
# scripts/test.sh, which passes this script and the suite names to scripts/timing-step.sh as one
# bash -c command. The paths come from scripts/build-dir.sh here, not from that command, so a
# build root with spaces in it cannot change what the command deletes (#195).
# On a failure, prints the failing tests and their messages from the result bundle.
#
# Usage: scripts/integration-timing-tests.sh <suite>...
set -uo pipefail
cd "$(dirname "$0")/.." || exit
source scripts/build-dir.sh

if [[ $# -eq 0 ]]; then
  echo "Usage: $0 <suite>..." >&2
  exit 2
fi
only=()
for suite in "$@"; do only+=("-only-testing:ScrunchIntegrationTests/$suite"); done

bundle="$SCRUNCH_BUILD_ROOT/IntegrationTimingTests.xcresult"
status=0
rm -rf "$bundle"
xcodebuild -project app/Scrunch.xcodeproj -scheme Scrunch -configuration Debug \
  -derivedDataPath "$SCRUNCH_BUILD_ROOT/DerivedDataTests" -quiet test \
  -resultBundlePath "$bundle" "${only[@]}" || status=$?
if ((status != 0)); then scripts/xcresult-failures.sh "$bundle"; fi
exit "$status"
