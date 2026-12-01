#!/usr/bin/env bash
# Turns the Timing step's result into its line in the summary of scripts/test.sh, and exits
# non-zero when that result fails the run.
#
# Usage: scripts/timing-summary.sh <exit status of timing-step.sh> <its output file>
set -uo pipefail

status="$1"
result="$(tail -1 "$2" 2>/dev/null)"

case "$result" in
  "Timing: skipped (CI)")
    echo "SKIPPED  $result"
    ;;
  "Timing: skipped: machine busy"*)
    echo "BUSY     $result"
    exit 1
    ;;
  Timing:*)
    if [[ "$status" == 0 ]]; then
      echo "ok       $result"
    else
      echo "FAILED   $result"
      exit 1
    fi
    ;;
  *)
    # timing-step.sh did not get as far as a result: it could not start, or it was stopped.
    if [[ -z "$result" ]]; then result="no output"; else result="no result line"; fi
    echo "FAILED   Timing: $result (exit $status)"
    exit 1
    ;;
esac
