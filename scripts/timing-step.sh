#!/usr/bin/env bash
# Runs the timing tests: the tests that assert on wall-clock time, and so fail on a loaded
# machine. Waits until the 1-minute load average is below a threshold, then runs each command,
# and runs a failed one once more. The last line of output is the result:
#
#   Timing: passed
#   Timing: failed
#   Timing: skipped: machine busy (load N)   the load stayed high until the cap; exits 1
#   Timing: skipped (CI)                     SCRUNCH_SKIP_TIMING=1; exits 0
#
# Usage: scripts/timing-step.sh <command> [<command>...]   (each command is run by bash -c)
#
# Environment:
#   SCRUNCH_SKIP_TIMING=1     skip the timing tests and do not fail (CI: its runners are too
#                             slow and too shared for wall-clock budgets)
#   SCRUNCH_TIMING_MAX_LOAD   the load threshold; default 10
#   SCRUNCH_TIMING_WAIT_CAP   how long to wait for the load to drop, in seconds; default 600
#   SCRUNCH_TIMING_POLL       how often to read the load, in seconds; default 30
#   SCRUNCH_TIMING_LOAD_CMD   prints the 1-minute load average; default reads vm.loadavg
set -uo pipefail

if [[ $# -eq 0 ]]; then
  echo "Usage: $0 <command> [<command>...]" >&2
  exit 2
fi

if [[ "${SCRUNCH_SKIP_TIMING:-}" == 1 ]]; then
  echo "SCRUNCH_SKIP_TIMING=1: the timing tests do not run."
  echo "Timing: skipped (CI)"
  exit 0
fi

max_load="${SCRUNCH_TIMING_MAX_LOAD:-10}"
cap="${SCRUNCH_TIMING_WAIT_CAP:-600}"
poll="${SCRUNCH_TIMING_POLL:-30}"
# vm.loadavg reads "{ 1min 5min 15min }".
# shellcheck disable=SC2016 # expanded by awk, not here
load_cmd="${SCRUNCH_TIMING_LOAD_CMD:-sysctl -n vm.loadavg | awk '{print \$2}'}"

read_load() { bash -c "$load_cmd" | tr -d '[:space:]'; }
# busy <load>: the load is at or above the threshold.
busy() { awk -v load="$1" -v max="$max_load" 'BEGIN { exit !(load >= max) }'; }

load="$(read_load)"
echo "Load $load (threshold $max_load, waits up to $cap s)"
waited=0
while busy "$load"; do
  if ((waited >= cap)); then
    echo "Timing: skipped: machine busy (load $load)"
    exit 1
  fi
  echo "Load $load; waiting ${poll} s (waited $waited s of $cap s)"
  sleep "$poll"
  waited=$((waited + poll))
  load="$(read_load)"
done

failed=()
for command in "$@"; do
  echo "--> $command"
  if bash -c "$command"; then continue; fi
  echo "--> Failed; running it once more: $command"
  bash -c "$command" || failed+=("$command")
done

if ((${#failed[@]})); then
  printf 'Failed twice: %s\n' "${failed[@]}"
  echo "Timing: failed"
  exit 1
fi
echo "Timing: passed"
