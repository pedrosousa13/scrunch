#!/usr/bin/env bash
# Tests the lock that keeps two runs of build-engine.sh from rewriting app/Frameworks at once
# (#8): a second run waits for the first and reuses its build, a lock left by a killed run is
# taken over, and a wait that times out names the PID that holds the lock. The build is a
# stand-in (SCRUNCH_ENGINE_BUILD_CMD) and the lock lives in a temporary directory; nothing
# here builds. The runs wait on files, not on the clock.
set -euo pipefail
cd "$(dirname "$0")/.."

fail=0
pass() { echo "ok: $1"; }
flunk() { echo "FAIL: $1"; fail=1; }

tmp="$(mktemp -d)"
cleanup() {
  touch "$tmp/go" # lets any stand-in build that is still waiting end
  rm -rf "$tmp"
}
trap cleanup EXIT

export SCRUNCH_ENGINE_LOCK="$tmp/engine.lock"
export SCRUNCH_ENGINE_LOCK_POLL=0.05
export SCRUNCH_ENGINE_LOCK_TIMEOUT=30

# A stand-in build: it says it started, waits for $tmp/go, counts itself in $tmp/builds and
# exits with <status>.
build_cmd() {
  echo "touch '$tmp/started'; while [ ! -e '$tmp/go' ]; do sleep 0.05; done; echo built >>'$tmp/builds'; exit ${1:-0}"
}
builds() { if [[ -f "$tmp/builds" ]]; then wc -l <"$tmp/builds" | tr -d ' '; else echo 0; fi; }
reset() { rm -rf "$tmp/started" "$tmp/go" "$tmp/builds" "$tmp"/*.out; }

# wait_until <what> <command...>: polls the command until it succeeds, for at most 20 s.
wait_until() {
  local what="$1" i
  shift
  for ((i = 0; i < 400; i++)); do
    if "$@"; then return 0; fi
    sleep 0.05
  done
  flunk "gave up waiting for $what"
  return 1
}
waiting_on() { grep -q "Waiting for PID $1" "$2" 2>/dev/null; }

# run <output file> <build command>: runs build-engine.sh in the background; sets $pid.
run() {
  SCRUNCH_ENGINE_BUILD_CMD="$2" perl -e 'alarm 60; exec @ARGV' scripts/build-engine.sh >"$1" 2>&1 &
  pid=$!
}

# A PID that belonged to a process that has ended.
dead_pid() {
  true &
  local p=$!
  wait "$p"
  echo "$p"
}

echo "--> A second run waits for the first, then reuses its build"
reset
run "$tmp/a.out" "$(build_cmd)"
a=$pid
wait_until "the first build to start" test -e "$tmp/started"
run "$tmp/b.out" "$(build_cmd)"
b=$pid
wait_until "the second run to wait" waiting_on "$a" "$tmp/b.out"
if [[ "$(builds)" == 0 ]]; then pass "the second run waits while the first builds"; else flunk "a build finished before the first was let go"; fi
touch "$tmp/go"
sa=0 sb=0
wait "$a" || sa=$?
wait "$b" || sb=$?
if [[ $sa -eq 0 && $sb -eq 0 ]]; then pass "both runs succeed"; else flunk "exit $sa and $sb; second run: $(cat "$tmp/b.out")"; fi
if [[ "$(builds)" == 1 ]]; then pass "the engine is built once"; else flunk "built $(builds) times"; fi
if grep -q "Reusing the engine build" "$tmp/b.out"; then pass "the second run says it reuses the build"; else flunk "second run: $(cat "$tmp/b.out")"; fi
if [[ ! -e "$SCRUNCH_ENGINE_LOCK" ]]; then pass "the lock is released"; else flunk "the lock is still there"; fi

echo "--> After a failed build, the waiting run builds again"
reset
run "$tmp/a.out" "$(build_cmd 3)"
a=$pid
wait_until "the first build to start" test -e "$tmp/started"
run "$tmp/b.out" "$(build_cmd)"
b=$pid
wait_until "the second run to wait" waiting_on "$a" "$tmp/b.out"
touch "$tmp/go"
sa=0 sb=0
wait "$a" || sa=$?
wait "$b" || sb=$?
if [[ $sa -eq 3 && $sb -eq 0 ]]; then pass "the failure is the first run's alone"; else flunk "exit $sa and $sb, expected 3 and 0"; fi
if [[ "$(builds)" == 2 ]]; then pass "the second run builds"; else flunk "built $(builds) times, expected 2"; fi
if [[ ! -e "$SCRUNCH_ENGINE_LOCK" ]]; then pass "the lock is released after a failure"; else flunk "the lock is still there"; fi

echo "--> A killed run leaves no lock that blocks the next one"
reset
# This stand-in does not count itself: the build it starts outlives the killed run.
run "$tmp/a.out" "touch '$tmp/started'; while [ ! -e '$tmp/go' ]; do sleep 0.05; done"
a=$pid
wait_until "the first build to start" test -e "$tmp/started"
kill -9 "$a"
wait "$a" 2>/dev/null || true
touch "$tmp/go"
run "$tmp/b.out" "$(build_cmd)"
sb=0
wait "$pid" || sb=$?
if [[ $sb -eq 0 && "$(builds)" == 1 ]]; then pass "the next run takes the lock over and builds"; else flunk "exit $sb, built $(builds) times; output: $(cat "$tmp/b.out")"; fi
if grep -q "PID $a" "$tmp/b.out"; then pass "it names the dead PID it took over from"; else flunk "output: $(cat "$tmp/b.out")"; fi

echo "--> A lock whose PID file is missing does not block forever"
reset
touch "$tmp/go"
mkdir "$SCRUNCH_ENGINE_LOCK"
run "$tmp/b.out" "$(build_cmd)"
sb=0
wait "$pid" || sb=$?
if [[ $sb -eq 0 && "$(builds)" == 1 ]]; then pass "a lock with no PID is taken over"; else flunk "exit $sb, built $(builds) times; output: $(cat "$tmp/b.out")"; fi

echo "--> A wait that times out names the PID that holds the lock"
reset
touch "$tmp/go"
sleep 60 &
holder=$!
mkdir "$SCRUNCH_ENGINE_LOCK"
echo "$holder" >"$SCRUNCH_ENGINE_LOCK/pid"
SCRUNCH_ENGINE_LOCK_TIMEOUT=1 run "$tmp/b.out" "$(build_cmd)"
sb=0
wait "$pid" || sb=$?
kill "$holder" 2>/dev/null || true
wait "$holder" 2>/dev/null || true
if [[ $sb -ne 0 && "$(builds)" == 0 ]]; then pass "the run fails without building"; else flunk "exit $sb, built $(builds) times"; fi
if grep -q "Timed out.*PID $holder" "$tmp/b.out"; then pass "the message names PID $holder"; else flunk "output: $(cat "$tmp/b.out")"; fi
if [[ "$(cat "$SCRUNCH_ENGINE_LOCK/pid" 2>/dev/null)" == "$holder" ]]; then pass "the holder's lock is left alone"; else flunk "the holder's lock was changed"; fi
rm -rf "$SCRUNCH_ENGINE_LOCK"

echo "--> A dead PID in the lock is taken over"
reset
touch "$tmp/go"
gone="$(dead_pid)"
mkdir "$SCRUNCH_ENGINE_LOCK"
echo "$gone" >"$SCRUNCH_ENGINE_LOCK/pid"
run "$tmp/b.out" "$(build_cmd)"
sb=0
wait "$pid" || sb=$?
if [[ $sb -eq 0 && "$(builds)" == 1 && ! -e "$SCRUNCH_ENGINE_LOCK" ]]; then pass "stale lock taken over, build ran, lock released"; else flunk "exit $sb, built $(builds) times; output: $(cat "$tmp/b.out")"; fi

if ((fail)); then
  echo "Engine lock tests failed."
  exit 1
fi
echo "Engine lock tests passed."
