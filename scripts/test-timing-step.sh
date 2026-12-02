#!/usr/bin/env bash
# Tests the Timing step's scripts: timing-step.sh (the load gate, the retry and the result it
# reports), timing-summary.sh (its line in the summary of scripts/test.sh) and
# check-timing-tests.sh (the Rust timing test names and the integration timing suites'
# declarations). The load reader and the timing commands are stand-ins; nothing here builds.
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
runs() { if [[ -f "$tmp/$1" ]]; then wc -l <"$tmp/$1" | tr -d ' '; else echo 0; fi; }

# Settings for the next step, after the defaults: no waiting. `settings=()` for the script's
# own defaults.
default_settings=(SCRUNCH_TIMING_POLL=1 SCRUNCH_TIMING_WAIT_CAP=0)
settings=("${default_settings[@]}")

# step <load> <command...>: runs timing-step.sh with a fixed load reading, the settings above
# and none of the caller's environment, for at most 30 s. Sets $out and $status.
step() {
  local load="$1"
  shift
  status=0
  out="$(env -u SCRUNCH_SKIP_TIMING -u SCRUNCH_TIMING_MAX_LOAD -u SCRUNCH_TIMING_WAIT_CAP \
    -u SCRUNCH_TIMING_POLL SCRUNCH_TIMING_LOAD_CMD="echo '$load'" \
    ${settings[@]+"${settings[@]}"} perl -e 'alarm 30; exec @ARGV' scripts/timing-step.sh "$@" 2>&1)" ||
    status=$?
  settings=("${default_settings[@]}")
}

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

echo "--> A load that cannot be read counts as busy"
step "" "$(counts empty-load)"
expect "empty reading" nonzero "Timing: skipped: machine busy (load unreadable: '')" empty-load 0
step "n/a" "$(counts text-load)"
expect "non-numeric reading" nonzero "Timing: skipped: machine busy (load unreadable: 'n/a')" text-load 0

echo "--> SCRUNCH_TIMING_MAX_LOAD overrides the threshold"
settings+=(SCRUNCH_TIMING_MAX_LOAD=20)
step 12.5 "$(counts raised)"
expect "load 12.5 under a threshold of 20" zero "Timing: passed" raised 1
settings+=(SCRUNCH_TIMING_MAX_LOAD=2)
step 2.5 "$(counts lowered)"
expect "load 2.5 over a threshold of 2" nonzero "Timing: skipped: machine busy (load 2.5)" lowered 0
settings+=(SCRUNCH_TIMING_MAX_LOAD=ten)
step 2.5 "$(counts bad-threshold)"
if [[ "$status" -ne 0 && "$(runs bad-threshold)" == 0 ]] && grep -q "must be a number" <<<"$out"; then
  pass "a threshold that is not a number is refused"
else
  flunk "threshold 'ten': exit $status, ran $(runs bad-threshold) times; output: $out"
fi

echo "--> SCRUNCH_SKIP_TIMING=1 skips the step and does not fail"
settings+=(SCRUNCH_SKIP_TIMING=1)
step 12.5 "$(counts ci-busy)"
expect "busy machine" zero "Timing: skipped (CI)" ci-busy 0
settings+=(SCRUNCH_SKIP_TIMING=1)
step 2.5 "$(counts ci-idle)"
expect "idle machine" zero "Timing: skipped (CI)" ci-idle 0

echo "--> The step waits for the load to drop, up to the cap"
printf '%s\n' 15 14 3 >"$tmp/loads"
reader="n=\$(wc -l <'$tmp/load-reads' 2>/dev/null || echo 0); echo r >>'$tmp/load-reads'; sed -n \"\$((n + 1))p\" '$tmp/loads'"
settings=(SCRUNCH_TIMING_POLL=1 SCRUNCH_TIMING_WAIT_CAP=5 SCRUNCH_TIMING_LOAD_CMD="$reader")
step unused "$(counts waited)"
expect "load drops on the third reading" zero "Timing: passed" waited 1
settings=(SCRUNCH_TIMING_POLL=1 SCRUNCH_TIMING_WAIT_CAP=2)
step 15 "$(counts capped)"
expect "load never drops" nonzero "Timing: skipped: machine busy (load 15)" capped 0
settings=(SCRUNCH_TIMING_POLL=0 SCRUNCH_TIMING_WAIT_CAP=2)
step 15 "$(counts zero-poll)"
expect "a poll of 0 s still reaches the cap" nonzero "Timing: skipped: machine busy (load 15)" zero-poll 0

echo "--> After a failure, the load is read again: a machine that got busy during the run is busy"
# loads <name> <load...>: a load reader that prints the given loads one per reading, and
# counts its readings in <name>-reads.
loads() {
  local name="$1"
  shift
  printf '%s\n' "$@" >"$tmp/$name-loads"
  echo "n=\$(wc -l <'$tmp/$name-reads' 2>/dev/null || echo 0); echo r >>'$tmp/$name-reads'; sed -n \"\$((n + 1))p\" '$tmp/$name-loads'"
}
settings+=(SCRUNCH_TIMING_LOAD_CMD="$(loads calm 2.5 3)")
step unused "$(counts calm-fail 1)"
expect "low load before and after a failure" nonzero "Timing: failed" calm-fail 2
settings+=(SCRUNCH_TIMING_LOAD_CMD="$(loads rose 2.5 28)")
step unused "$(counts rose-fail 1)"
expect "load rose to 28 during a failing run" nonzero \
  "Timing: skipped: machine busy during the run (load 28)" rose-fail 2
settings+=(SCRUNCH_TIMING_LOAD_CMD="$(loads lost 2.5 n/a)")
step unused "$(counts lost-fail 1)"
expect "unreadable load after a failure" nonzero \
  "Timing: skipped: machine busy during the run (load unreadable: 'n/a')" lost-fail 2
settings+=(SCRUNCH_TIMING_LOAD_CMD="$(loads rose-pass 2.5 28)")
step unused "$(counts rose-pass)"
expect "load rose during a passing run" zero "Timing: passed" rose-pass 1
if [[ "$(runs rose-pass-reads)" == 1 ]]; then
  pass "a passing run reads the load only before it"
else
  flunk "a passing run read the load $(runs rose-pass-reads) times"
fi

echo "--> By default the step waits up to 10 minutes"
settings=()
step 1 "$(counts default-cap)"
if grep -q "threshold 10, waits up to 600 s" <<<"$out"; then pass "default threshold 10 and cap 600 s"; else flunk "no default cap in: $out"; fi

echo "--> The summary line for the Timing step"
# summary <what> <status: zero|nonzero> <expected line> <timing-step.sh exit status> [<output>]
summary() {
  local what="$1" want="$2" expected="$3" step_status="$4" line code=0
  printf '%s' "${5:-}" >"$tmp/step.log"
  line="$(scripts/timing-summary.sh "$step_status" "$tmp/step.log")" || code=$?
  if [[ "$want" == zero && "$code" -ne 0 ]] || [[ "$want" == nonzero && "$code" -eq 0 ]]; then
    flunk "$what: exit $code, expected $want"
  elif [[ "$line" != "$expected" ]]; then
    flunk "$what: '$line', expected '$expected'"
  else
    pass "$what"
  fi
}
summary "passed" zero "ok       Timing: passed" 0 $'Load 1\nTiming: passed\n'
summary "failed" nonzero "FAILED   Timing: failed" 1 $'Load 1\nTiming: failed\n'
summary "busy" nonzero "BUSY     Timing: skipped: machine busy (load 12)" 1 $'Timing: skipped: machine busy (load 12)\n'
summary "busy during the run" nonzero "BUSY     Timing: skipped: machine busy during the run (load 28)" 1 \
  $'Failed twice: cargo test\nTiming: skipped: machine busy during the run (load 28)\n'
summary "skipped on CI" zero "SKIPPED  Timing: skipped (CI)" 0 $'Timing: skipped (CI)\n'
summary "no output" nonzero "FAILED   Timing: no output (exit 127)" 127
# "cargo test" here is a line of fake log text, not a command, so it takes no --locked.
summary "no result line" nonzero "FAILED   Timing: no result line (exit 0)" 0 $'Load 1\n--> cargo test\n'

echo "--> Rust timing tests are ignored as timing and named timing_, and only they"
# names <what> <zero|nonzero> <message regex or ""> <Rust source>
names() {
  local what="$1" want="$2" message="$3" out code=0
  printf '%s\n' "$4" >"$tmp/case.rs"
  out="$(scripts/check-timing-tests.sh "$tmp/case.rs" 2>&1)" || code=$?
  if [[ "$want" == zero && "$code" -ne 0 ]] || [[ "$want" == nonzero && "$code" -eq 0 ]]; then
    flunk "$what: exit $code, expected $want; output: $out"
  elif [[ -n "$message" ]] && ! grep -qE -- "$message" <<<"$out"; then
    flunk "$what: expected /$message/, got: $out"
  else
    pass "$what"
  fi
}
names "a timing test and a benchmark, both named right" zero "" '
#[test]
/// Doc.
#[ignore = "timing"]
fn timing_fast() {}

#[test]
#[ignore = "benchmark"]
fn measures_speed() {}

fn timing_helper_that_is_not_a_test() {}'
names "a timing test not named timing_" nonzero "must start with timing_" '
#[test]
#[ignore = "timing"]
fn fast() {}'
names "a benchmark named timing_" nonzero "only #\[ignore = \"timing\"\] tests" '
#[test]
#[ignore = "benchmark"]
fn timing_of_a_benchmark() {}'
names "a test named timing_ that is not ignored" nonzero "only #\[ignore = \"timing\"\] tests" '
    #[test]
    fn timing_in_the_main_run() {}'
names "a timing ignore on a function that is not a test" nonzero "not a #\[test\]" '
#[ignore = "timing"]
fn timing_helper() {}'
names "the repository" zero "" "$(cat engine/tests/time_budget.rs)"

echo "--> Integration timing suites are declared where scripts/test.sh finds them"
# suites <what> <zero|nonzero> <message regex or ""> <Swift source>
suites() {
  local what="$1" want="$2" message="$3" out code=0
  printf '%s\n' "$4" >"$tmp/case.swift"
  out="$(scripts/check-timing-tests.sh "$tmp/case.swift" 2>&1)" || code=$?
  if [[ "$want" == zero && "$code" -ne 0 ]] || [[ "$want" == nonzero && "$code" -eq 0 ]]; then
    flunk "$what: exit $code, expected $want; output: $out"
  elif [[ -n "$message" ]] && ! grep -qE -- "$message" <<<"$out"; then
    flunk "$what: expected /$message/, got: $out"
  else
    pass "$what"
  fi
}
suites "a suite struct with attributes" zero "" '
@Suite(.serialized) struct HelperTimingTests {}
extension HelperTimingTests {}'
suites "a suite declared as a class" nonzero "must be declared as" '
@Suite final class HelperTimingTests {}'
suites "an indented suite" nonzero "must be declared as" '
enum Outer {
    @Suite struct HelperTimingTests {}
}'
suites "the integration tests" zero "" "$(cat app/IntegrationTests/DecoderHelperTests.swift)"

exit $fail
