#!/usr/bin/env bash
# Tests scripts/timing-step.sh: the load gate, the retry and the result it reports. The load
# reader and the timing commands are stand-ins; nothing here waits or builds.
set -euo pipefail
cd "$(dirname "$0")/.."

fail=0
pass() { echo "ok: $1"; }
flunk() { echo "FAIL: $1"; fail=1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# A command that counts its runs in <file> and exits with <status>.
counts() { echo "echo run >>'$tmp/$1'; exit ${2:-0}"; }
# A command that fails on its first run only.
fails_once() { echo "echo run >>'$tmp/$1'; [ \"\$(wc -l <'$tmp/$1')\" -gt 1 ]"; }
runs() { [[ -f "$tmp/$1" ]] && wc -l <"$tmp/$1" | tr -d ' ' || echo 0; }

# step <load> <command...>: runs the step with a fixed load, no waiting, and no environment
# of the caller's. Sets $out and $status.
step() {
  local load="$1"
  shift
  status=0
  out="$(env -u SCRUNCH_SKIP_TIMING -u SCRUNCH_TIMING_MAX_LOAD \
    SCRUNCH_TIMING_LOAD_CMD="echo $load" SCRUNCH_TIMING_POLL=0 SCRUNCH_TIMING_WAIT_CAP=0 \
    ${extra_env[@]+"${extra_env[@]}"} scripts/timing-step.sh "$@" 2>&1)" || status=$?
}
extra_env=()

# expect <what> <status: zero|nonzero> <result line> <file> <runs>
expect() {
  local what="$1" want="$2" result="$3" file="$4" want_runs="$5" got_runs
  got_runs="$(runs "$file")"
  if [[ "$want" == zero && "$status" -ne 0 ]] || [[ "$want" == nonzero && "$status" -eq 0 ]]; then
    flunk "$what: exit $status, expected $want; output: $out"
  elif [[ "$(tail -1 <<<"$out")" != "$result" ]]; then
    flunk "$what: last line '$(tail -1 <<<"$out")', expected '$result'"
  elif [[ "$got_runs" != "$want_runs" ]]; then
    flunk "$what: ran $got_runs times, expected $want_runs"
  else
    pass "$what"
  fi
}

echo "--> Below the load threshold, the timing tests run once"
step 2.5 "$(counts low)"
expect "low load, passing tests" zero "Timing: passed" low 1

echo "--> A failed timing run is retried once"
step 2.5 "$(fails_once flaky)"
expect "fails, then passes on the retry" zero "Timing: passed" flaky 2
step 2.5 "$(counts broken 1)"
expect "fails twice" nonzero "Timing: failed" broken 2

echo "--> Each command is retried on its own, and a failure does not stop the rest"
step 2.5 "$(counts first 1)" "$(counts second)"
expect "the first command fails" nonzero "Timing: failed" first 2
if [[ "$(runs second)" == 1 ]]; then pass "the second command still ran once"; else flunk "the second command ran $(runs second) times"; fi

echo "--> A machine busy until the cap is reported as busy, not as a failure"
step 12.5 "$(counts busy)"
expect "load above the default threshold of 10" nonzero "Timing: skipped: machine busy (load 12.5)" busy 0
step 10 "$(counts at-threshold)"
expect "load at the threshold is busy" nonzero "Timing: skipped: machine busy (load 10)" at-threshold 0
step 9.99 "$(counts under-threshold)"
expect "load just under the threshold runs" zero "Timing: passed" under-threshold 1

echo "--> SCRUNCH_TIMING_MAX_LOAD overrides the threshold"
extra_env=(SCRUNCH_TIMING_MAX_LOAD=20)
step 12.5 "$(counts raised)"
expect "load 12.5 under a threshold of 20" zero "Timing: passed" raised 1
extra_env=(SCRUNCH_TIMING_MAX_LOAD=2)
step 2.5 "$(counts lowered)"
expect "load 2.5 over a threshold of 2" nonzero "Timing: skipped: machine busy (load 2.5)" lowered 0

echo "--> SCRUNCH_SKIP_TIMING=1 skips the step and does not fail"
extra_env=(SCRUNCH_SKIP_TIMING=1)
step 12.5 "$(counts ci-busy)"
expect "busy machine" zero "Timing: skipped (CI)" ci-busy 0
step 2.5 "$(counts ci-idle)"
expect "idle machine" zero "Timing: skipped (CI)" ci-idle 0
extra_env=()

echo "--> The step waits for the load to drop, up to the cap"
printf '%s\n' 15 14 3 >"$tmp/loads"
loads="n=\$(wc -l <'$tmp/load-reads' 2>/dev/null || echo 0); echo r >>'$tmp/load-reads'; sed -n \"\$((n + 1))p\" '$tmp/loads'"
status=0
out="$(env -u SCRUNCH_SKIP_TIMING -u SCRUNCH_TIMING_MAX_LOAD SCRUNCH_TIMING_LOAD_CMD="$loads" \
  SCRUNCH_TIMING_POLL=1 SCRUNCH_TIMING_WAIT_CAP=5 scripts/timing-step.sh "$(counts waited)" 2>&1)" || status=$?
expect "load drops on the third reading" zero "Timing: passed" waited 1
status=0
out="$(env -u SCRUNCH_SKIP_TIMING -u SCRUNCH_TIMING_MAX_LOAD SCRUNCH_TIMING_LOAD_CMD="echo 15" \
  SCRUNCH_TIMING_POLL=1 SCRUNCH_TIMING_WAIT_CAP=2 scripts/timing-step.sh "$(counts capped)" 2>&1)" || status=$?
expect "load never drops" nonzero "Timing: skipped: machine busy (load 15)" capped 0

echo "--> By default the step waits up to 10 minutes"
status=0
out="$(env -u SCRUNCH_SKIP_TIMING -u SCRUNCH_TIMING_MAX_LOAD -u SCRUNCH_TIMING_WAIT_CAP \
  SCRUNCH_TIMING_LOAD_CMD="echo 1" scripts/timing-step.sh "$(counts default-cap)" 2>&1)" || status=$?
if grep -q "threshold 10, waits up to 600 s" <<<"$out"; then pass "default threshold 10 and cap 600 s"; else flunk "no default cap in: $out"; fi

exit $fail
