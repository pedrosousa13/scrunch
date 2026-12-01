#!/usr/bin/env bash
# Prints each failing test in an xcodebuild result bundle, with its failure message: with
# -quiet, xcodebuild lists failing Swift Testing tests as blank lines.
#
# Usage: scripts/xcresult-failures.sh <result bundle>
set -uo pipefail

bundle="$1"
if [[ ! -d "$bundle" ]]; then
  echo "No result bundle at $bundle: the tests did not run, or xcodebuild failed before them."
  exit 0
fi
if ! summary="$(xcrun xcresulttool get test-results summary --path "$bundle" 2>&1)"; then
  echo "xcresulttool could not read $bundle:"
  echo "$summary"
  exit 0
fi
if command -v jq >/dev/null; then
  jq -r '
    "Result: \(.result // "unknown"); \(.passedTests // 0) passed, \(.failedTests // 0) failed, \(.skippedTests // 0) skipped",
    (.testFailures[]? | "FAILED: \(.testIdentifierString // .testName // "?")\n  \(.failureText // "" | gsub("\n"; "\n  "))")
  ' <<<"$summary"
else
  echo "$summary"
fi
