#!/usr/bin/env bash
# Checks the rules that select the timing tests: tests that depend on a budget or timeout,
# which run only in the Timing step of scripts/test.sh.
#
# Rust, for every #[test] in the given .rs files (default: every Rust file git tracks). Timing
# runs them with
#
#   cargo test --locked --workspace --all-targets --no-fail-fast -- --ignored timing_
#
#   - a timing test is #[ignore = "timing"] and its name starts with timing_;
#   - every other test's name does not contain timing_, so no benchmark or other ignored test
#     is swept into the Timing step.
#
# Swift integration tests, in the given .swift files (default: app/IntegrationTests).
# xcodebuild selects tests by name only, so scripts/test.sh finds the timing suites with a
# pattern, and a suite declared otherwise would run in the main run and never in Timing:
#   - every type whose name ends in TimingTests is a struct declared as
#     `[@Attribute ...] struct <Name>TimingTests` at the start of a line.
#
# Usage: scripts/check-timing-tests.sh [<file.rs | file.swift>...]
set -euo pipefail
cd "$(dirname "$0")/.." || exit

if [[ $# -eq 0 ]]; then
  files=()
  while IFS= read -r file; do files+=("$file"); done < <(git ls-files '*.rs' 'app/IntegrationTests/*.swift')
  set -- "${files[@]}"
fi
rust=()
swift=()
for file in "$@"; do
  case "$file" in
    *.swift) swift+=("$file") ;;
    *) rust+=("$file") ;;
  esac
done

# The pattern scripts/test.sh finds the integration timing suites with; keep the two the same.
suite_pattern='^(@[^ ]+ )*struct [A-Za-z0-9_]+TimingTests'
bad_suites=0
for file in ${swift[@]+"${swift[@]}"}; do
  while IFS=: read -r line text; do
    if ! grep -qE "$suite_pattern" <<<"$text"; then
      echo "$file:$line: a TimingTests suite must be declared as \`[@Attribute ...] struct <Name>TimingTests\` at the start of a line, or scripts/test.sh will not find it"
      bad_suites=1
    fi
  done < <(grep -nE '(^|[^A-Za-z0-9_])(struct|class|enum|actor)[[:space:]]+[A-Za-z0-9_]+TimingTests([^A-Za-z0-9_]|$)' "$file" || true)
done
((${#rust[@]})) || { ((bad_suites == 0)) && echo "timing test names: ok"; exit "$bad_suites"; }
set -- "${rust[@]}"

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
' "$@" && ((bad_suites == 0)) && echo "timing test names: ok"
