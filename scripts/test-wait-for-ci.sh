#!/usr/bin/env bash
# Tests wait-for-ci.sh with a stand-in `gh`: it waits for the run of the branch's head SHA, not
# the latest run, passes on the watched run's result, and gives up when no run appears.
set -euo pipefail
cd "$(dirname "$0")/.."

fail=0
pass() { echo "ok: $1"; }
flunk() { echo "FAIL: $1"; fail=1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"

# The stand-in gh. The head is "new". `run list` returns only the old head's run until it has
# been called $NEW_AFTER times, then the new head's run first. `run watch` logs the run id and
# exits with $WATCH_STATUS. jq applies the script's --jq filter, as gh does.
cat >"$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
filter=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  [[ "${args[i]}" == --jq ]] && filter="${args[i + 1]}"
done
case "$1 $2" in
  "api repos/"*) echo '{"commit":{"sha":"new"}}' | jq -r "$filter" ;;
  "run list")
    echo x >>"$STATE/lists"
    if (($(wc -l <"$STATE/lists") > NEW_AFTER)); then
      json='[{"databaseId":2,"headSha":"new"},{"databaseId":1,"headSha":"old"}]'
    else
      json='[{"databaseId":1,"headSha":"old"}]'
    fi
    echo "$json" | jq -r "$filter" ;;
  "run watch") echo "$3" >>"$STATE/watched"; echo "$*" >"$STATE/watch-args"
    exit "${WATCH_STATUS:-0}" ;;
  *) echo "unexpected gh $*" >&2; exit 2 ;;
esac
STUB
chmod +x "$tmp/bin/gh"

# run <new_after> <watch_status>: sets $out, $status and $watched.
run() {
  rm -f "$tmp/lists" "$tmp/watched" "$tmp/watch-args"
  status=0
  out="$(PATH="$tmp/bin:$PATH" STATE="$tmp" NEW_AFTER="$1" WATCH_STATUS="$2" \
    SCRUNCH_CI_POLL=1 SCRUNCH_CI_WAIT_CAP=3 perl -e 'alarm 30; exec @ARGV' \
    scripts/wait-for-ci.sh some-branch 2>&1)" || status=$?
  watched="$(cat "$tmp/watched" 2>/dev/null || true)"
  watch_args="$(cat "$tmp/watch-args" 2>/dev/null || true)"
}

echo "--> The new head's run appears late: the old run is never watched"
run 2 0
if [[ "$status" -eq 0 && "$watched" == 2 ]]; then pass "waits for the head's run"
else flunk "waits for the head's run: exit $status, watched '$watched'; output: $out"; fi

echo "--> The watched run's failure is the script's failure"
run 0 1
if [[ "$status" -ne 0 && "$watched" == 2 ]]; then pass "fails when the run fails"
else flunk "fails when the run fails: exit $status, watched '$watched'; output: $out"; fi

echo "--> No run for the head within the wait: fails with a message"
run 99 0
if [[ "$status" -ne 0 && -z "$watched" && "$out" == *"No CI run for new"* ]]; then
  pass "gives up after the wait"
else flunk "gives up after the wait: exit $status, watched '$watched'; output: $out"; fi

echo "--> The watch refreshes once a minute, not gh's default of every 3 s"
run 0 0
if [[ "$watch_args" == *"--interval 60"* ]]; then pass "watches with a 60 s interval"
else flunk "watches with a 60 s interval: gh got '$watch_args'"; fi

exit "$fail"
