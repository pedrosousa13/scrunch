#!/usr/bin/env bash
# Runs the timing tests: the tests that depend on a budget or timeout, and so fail on a loaded
# machine. Waits until the 1-minute load average is below a threshold, then runs each command,
# and runs a failed one once more. If a command fails both times, it reads the load again: a
# machine that got busy during the run is reported as busy, not as a failure. The last line of
# output is the result:
#
#   Timing: passed
#   Timing: failed                           a command failed twice, and the load after the
#                                            run is below the threshold
#   Timing: skipped: machine busy (load N)   the load stayed high, or unreadable, until the
#                                            cap; exits 1
#   Timing: skipped: machine busy during the run (load N)
#                                            a command failed twice, and the load after the
#                                            run is high, or unreadable; exits 1
#   Timing: skipped (CI)                     SCRUNCH_SKIP_TIMING=1; exits 0
#
# Usage: scripts/timing-step.sh <command> [<command>...]   (each command is run by bash -c)
#
# Environment:
#   SCRUNCH_SKIP_TIMING=1     skip the timing tests and do not fail (CI: its runners are too
#                             slow and too shared for wall-clock budgets)
#   SCRUNCH_TIMING_MAX_LOAD   the load threshold; default 10
#   SCRUNCH_TIMING_WAIT_CAP   how long to wait for the load to drop, in seconds; default 600
#   SCRUNCH_TIMING_POLL       how often to read the load, in seconds (at least 1); default 30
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

number='^[0-9]+([.][0-9]+)?$'
if ! [[ "$max_load" =~ $number ]]; then
  echo "SCRUNCH_TIMING_MAX_LOAD must be a number, not '$max_load'" >&2
  exit 2
fi
if ! [[ "$cap" =~ ^[0-9]+$ && "$poll" =~ ^[0-9]+$ ]]; then
  echo "SCRUNCH_TIMING_WAIT_CAP and SCRUNCH_TIMING_POLL must be whole seconds" >&2
  exit 2
fi
# A poll of 0 s would never add to the time waited, so the wait would never end.
if ((poll < 1)); then poll=1; fi

read_load() { bash -c "$load_cmd" 2>/dev/null | tr -d '[:space:]'; }
# busy <load>: the load is at or above the threshold, or is not a number: the gate fails
# closed, so a load it cannot read never lets the timing tests run.
busy() {
  [[ "$1" =~ $number ]] || return 0
  awk -v load="$1" -v max="$max_load" 'BEGIN { exit !(load >= max) }'
}
# shown <load>: the load as the result line shows it.
shown() { if [[ "$1" =~ $number ]]; then echo "load $1"; else echo "load unreadable: '$1'"; fi; }

load="$(read_load)"
echo "Load $load (threshold $max_load, waits up to $cap s)"
waited=0
while busy "$load"; do
  if ((waited >= cap)); then
    echo "Timing: skipped: machine busy ($(shown "$load"))"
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
  # Other sessions can raise the load during the run, and that makes budgets overrun: read it
  # again, and report a machine that got busy as busy, not as a failure.
  load="$(read_load)"
  echo "Load after the run $load (threshold $max_load)"
  if busy "$load"; then
    echo "Timing: skipped: machine busy during the run ($(shown "$load"))"
    exit 1
  fi
  echo "Timing: failed"
  exit 1
fi
echo "Timing: passed"
