#!/usr/bin/env bash
# Checks the naming rule that selects the Rust timing tests: tests that depend on a budget or
# timeout, which run only in the Timing step of scripts/test.sh, with
#
#   cargo test --workspace --all-targets --no-fail-fast -- --ignored timing_
#
# The rule, for every #[test] in the given files (default: every Rust file git tracks):
#   - a timing test is #[ignore = "timing"] and its name starts with timing_;
#   - every other test's name does not contain timing_, so no benchmark or other ignored test
#     is swept into the Timing step.
#
# Usage: scripts/check-timing-tests.sh [<file.rs>...]
set -euo pipefail
cd "$(dirname "$0")/.." || exit

if [[ $# -eq 0 ]]; then
  files=()
  while IFS= read -r file; do files+=("$file"); done < <(git ls-files '*.rs')
  set -- "${files[@]}"
fi

# Attributes and comments sit between #[test] and its fn; any other line ends the block.
awk '
  function reset() { is_test = 0; is_timing = 0 }
  FNR == 1 { reset() }
  /^[[:space:]]*#\[test\]/ { is_test = 1; next }
  /^[[:space:]]*#\[ignore = "timing"\]/ { is_timing = 1; next }
  /^[[:space:]]*(#\[|\/\/|$)/ { next }
  /^[[:space:]]*(pub(\([^)]*\))? )?(async )?fn [A-Za-z0-9_]+/ {
    name = $0
    sub(/^[^f]*fn /, "", name)
    sub(/[^A-Za-z0-9_].*$/, "", name)
    where = FILENAME ":" FNR ": " name
    if (is_timing && !is_test) {
      print where ": #[ignore = \"timing\"] on a function that is not a #[test]"; bad = 1
    } else if (is_timing && name !~ /^timing_/) {
      print where ": a timing test name must start with timing_"; bad = 1
    } else if (is_test && !is_timing && name ~ /timing_/) {
      print where ": only #[ignore = \"timing\"] tests may have timing_ in their name"; bad = 1
    }
    reset(); next
  }
  { reset() }
  END { exit bad }
' "$@" && echo "timing test names: ok"
