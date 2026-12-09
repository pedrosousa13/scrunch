#!/usr/bin/env bash
# Tests the lock that keeps two runs of build-engine.sh from rewriting app/Frameworks at once
# (#8): a second run waits for the first and reuses its build, but never one followed by a
# failed build; a lock left by a killed run is taken over, by one run only when several find
# it, and a run that takes the lock while another deletes it is not harmed; and a wait that
# times out names the PID that holds the lock. The build is a stand-in
# (SCRUNCH_ENGINE_BUILD_CMD) and the lock lives in a temporary directory; nothing here builds.
# The runs wait on files, not on the clock, except one case that needs a run to sleep 4 s
# between checks. Every run and stand-in build is stopped on exit, and the last case checks
# that none is left.
set -euo pipefail
cd "$(dirname "$0")/.."

fail=0
pass() { echo "ok: $1"; }
flunk() { echo "FAIL: $1"; fail=1; }

tmp="$(mktemp -d)"
# Each background run gets its own process group (job control), so stopping it also stops the
# stand-in build it started, even after build-engine.sh itself was killed.
set -m
jobs_started=()
stop_all() {
  local p
  for p in ${jobs_started[@]+"${jobs_started[@]}"}; do kill -TERM -- "-$p" 2>/dev/null || true; done
  for p in ${jobs_started[@]+"${jobs_started[@]}"}; do kill -KILL -- "-$p" 2>/dev/null || true; done
  for p in ${jobs_started[@]+"${jobs_started[@]}"}; do wait "$p" 2>/dev/null || true; done
  jobs_started=()
}
cleanup() {
  stop_all
  rm -rf "$tmp"
}
trap cleanup EXIT

# build-engine.sh creates the build root and its marker: keep them in the temporary directory.
export SCRUNCH_BUILD_ROOT="$tmp/root"
export SCRUNCH_ENGINE_LOCK="$tmp/engine.lock"
export SCRUNCH_ENGINE_LOCK_POLL=0.05
# Far above any wait here, even on a loaded machine (#182); the timeout case sets its own 1 s.
export SCRUNCH_ENGINE_LOCK_TIMEOUT=300

# A stand-in build: it says it started, waits for $tmp/go, counts itself in $tmp/builds and
# exits with <status> (build_cmd [<status>] [<go file>]). Two stand-ins running at once leave $tmp/overlap. It gives up once $tmp
# is gone.
build_cmd() {
  echo "mkdir '$tmp/busy' 2>/dev/null || touch '$tmp/overlap'; touch '$tmp/started'; $(wait_go "${2:-go}"); echo built >>'$tmp/builds'; rmdir '$tmp/busy' 2>/dev/null; exit ${1:-0}"
}
# wait_go [<file>]: shell code that waits for $tmp/<file> (default go).
wait_go() { echo "while [ ! -e '$tmp/${1:-go}' ]; do [ -d '$tmp' ] || exit 9; sleep 0.05; done"; }
builds() { if [[ -f "$tmp/builds" ]]; then wc -l <"$tmp/builds" | tr -d ' '; else echo 0; fi; }
reset() { rm -rf "$tmp/started" "$tmp/go" "$tmp/builds" "$tmp/busy" "$tmp/overlap" "$tmp/go2" "$tmp"/*.out; }

# wait_until <what> <command...>: polls the command until it succeeds, for at least 120 s (more
# on a loaded machine, where each poll takes longer).
wait_until() {
  local what="$1" i
  shift
  for ((i = 0; i < 2400; i++)); do
    if "$@"; then return 0; fi
    sleep 0.05
  done
  flunk "gave up waiting for $what"
  return 1
}
waiting_on() { grep -q "Waiting for PID $1" "$2" 2>/dev/null; }

# run <output file> <build command>: runs build-engine.sh in the background; sets $pid. A run
# that is still going after 330 s, past SCRUNCH_ENGINE_LOCK_TIMEOUT, is stopped.
run() {
  SCRUNCH_ENGINE_BUILD_CMD="$2" perl -e 'alarm 330; exec @ARGV' scripts/build-engine.sh >"$1" 2>&1 &
  pid=$!
  jobs_started+=("$pid")
}
# hold: a stand-in for a live run that holds the lock; sets $pid.
hold() {
  sleep 60 &
  pid=$!
  jobs_started+=("$pid")
}

# A PID that belonged to a process that has ended.
dead_pid() { sh -c 'echo $$'; }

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
run "$tmp/a.out" "touch '$tmp/started'; $(wait_go)"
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

echo "--> An empty lock directory, as the first version of the lock left, does not block"
reset
touch "$tmp/go"
mkdir "$SCRUNCH_ENGINE_LOCK"
run "$tmp/b.out" "$(build_cmd)"
sb=0
wait "$pid" || sb=$?
if [[ $sb -eq 0 && "$(builds)" == 1 ]]; then pass "the empty lock is replaced"; else flunk "exit $sb, built $(builds) times; output: $(cat "$tmp/b.out")"; fi

echo "--> A wait that times out names the PID that holds the lock"
reset
touch "$tmp/go"
hold
holder=$pid
mkdir "$SCRUNCH_ENGINE_LOCK"
echo "$holder" >"$SCRUNCH_ENGINE_LOCK/pid"
SCRUNCH_ENGINE_LOCK_TIMEOUT=1 run "$tmp/b.out" "$(build_cmd)"
sb=0
wait "$pid" || sb=$?
stop_all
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

echo "--> A run that waited does not reuse a build when the latest one failed"
# H1 builds while W waits. H1 succeeds; H2 starts, takes the lock before W checks again, and
# fails. W must build, not reuse H1's build.
reset
run "$tmp/h1.out" "$(build_cmd)"
h1=$pid
wait_until "H1 to start" test -e "$tmp/started"
# W checks the lock, says it waits, then sleeps 4 s: H1 ends and H2 takes the lock in that time.
SCRUNCH_ENGINE_LOCK_POLL=4 run "$tmp/w.out" "$(build_cmd)"
w=$pid
wait_until "W to wait for H1" waiting_on "$h1" "$tmp/w.out"
touch "$tmp/go"
s1=0
wait "$h1" || s1=$?
run "$tmp/h2.out" "$(build_cmd 3 go2)"
h2=$pid
wait_until "W to wait for H2" waiting_on "$h2" "$tmp/w.out"
touch "$tmp/go2"
s2=0 sw=0
wait "$h2" || s2=$?
wait "$w" || sw=$?
if [[ $s1 -eq 0 && $s2 -eq 3 && $sw -eq 0 ]]; then pass "H1 succeeds, H2 fails, W succeeds"; else flunk "exit $s1, $s2 and $sw, expected 0, 3 and 0"; fi
if ! grep -q "Reusing" "$tmp/w.out" && [[ "$(builds)" == 3 ]]; then pass "W builds after H2's failure"; else flunk "built $(builds) times, expected 3; W: $(cat "$tmp/w.out")"; fi

echo "--> A run that takes a lock while another run deletes it leaves that run unharmed"
# Deleting a lock directory is two steps, its pid file and then the directory. In between, the
# lock is an empty directory, and another run can rename its own lock into place. This case
# stops A there: A's rm -rf is a stand-in that, for the first directory that holds a dead PID,
# deletes the files, touches $tmp/rm-paused and waits for $tmp/rm-go before the rmdir.
reset
rm -rf "$tmp/bin" "$tmp/rm-paused" "$tmp/rm-go"
mkdir "$tmp/bin"
cat >"$tmp/bin/rm" <<EOS
#!/bin/bash
d="\${@: -1}"
if [[ "\$1" == -rf && -f "\$d/pid" && ! -e '$tmp/rm-paused' ]] && ! ps -p "\$(cat "\$d/pid")" >/dev/null; then
  /bin/rm -f "\$d"/*
  touch '$tmp/rm-paused'
  $(wait_go rm-go)
  exec /bin/rmdir "\$d"
fi
exec /bin/rm "\$@"
EOS
chmod +x "$tmp/bin/rm"
touch "$tmp/go"
gone="$(dead_pid)"
mkdir "$SCRUNCH_ENGINE_LOCK"
echo "$gone" >"$SCRUNCH_ENGINE_LOCK/pid"
PATH="$tmp/bin:$PATH" run "$tmp/a.out" "$(build_cmd)"
a=$pid
wait_until "A to stop in the middle of deleting the dead PID's lock" test -e "$tmp/rm-paused"
run "$tmp/b.out" "$(build_cmd)"
sb=0
wait "$pid" || sb=$?
touch "$tmp/rm-go"
sa=0
wait "$a" || sa=$?
if [[ $sa -eq 0 && $sb -eq 0 ]]; then pass "both runs succeed"; else flunk "exit $sa and $sb; A: $(cat "$tmp/a.out"); B: $(cat "$tmp/b.out")"; fi
# B builds; A then builds again or reuses B's build, depending on whether it saw B's lock.
if [[ ! -e "$tmp/overlap" ]]; then pass "never two builds at once"; else flunk "two builds ran at once"; fi
if [[ ! -e "$SCRUNCH_ENGINE_LOCK" ]]; then pass "the lock is released"; else flunk "the lock is still there"; fi

echo "--> Runs that find a dead PID's lock at once build one at a time"
reset
gone="$(dead_pid)"
mkdir "$SCRUNCH_ENGINE_LOCK"
echo "$gone" >"$SCRUNCH_ENGINE_LOCK/pid"
runs=()
for n in 1 2 3 4 5; do
  run "$tmp/r$n.out" "$(build_cmd)"
  runs+=("$pid")
done
wait_until "a build to start" test -e "$tmp/started"
first="$(cat "$SCRUNCH_ENGINE_LOCK/pid")"
for n in 1 2 3 4 5; do
  if [[ "${runs[n - 1]}" != "$first" ]]; then
    wait_until "run $n to wait" waiting_on "$first" "$tmp/r$n.out" ||
      echo "r$n (PID ${runs[n - 1]}) output: $(cat "$tmp/r$n.out")"
  fi
done
touch "$tmp/go"
statuses="" failed=""
for n in 1 2 3 4 5; do
  st=0
  wait "${runs[n - 1]}" || st=$?
  statuses+="$st "
  if ((st)); then failed+="
r$n (PID ${runs[n - 1]}) exited $st: $(cat "$tmp/r$n.out")"; fi
done
if [[ -z "$failed" ]]; then pass "all five runs succeed"; else flunk "exit statuses: $statuses(build by PID $first)$failed"; fi
if [[ ! -e "$tmp/overlap" && "$(builds)" == 1 ]]; then pass "one build, never two at once"; else flunk "built $(builds) times; overlap: $([[ -e "$tmp/overlap" ]] && echo yes || echo no)"; fi
if [[ ! -e "$SCRUNCH_ENGINE_LOCK" ]]; then pass "the lock is released"; else flunk "the lock is still there"; fi

echo "--> No process is left behind"
stop_all
if ! pgrep -f "$tmp" >/dev/null; then pass "no stand-in build or run is still running"; else flunk "still running: $(pgrep -lf "$tmp")"; fi

if ((fail)); then
  echo "Engine lock tests failed."
  exit 1
fi
echo "Engine lock tests passed."
