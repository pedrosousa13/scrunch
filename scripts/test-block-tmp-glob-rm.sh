#!/usr/bin/env bash
# Tests the Claude Code hook that refuses a glob delete in the shared temp folders (#35):
# feeds it PreToolUse JSON for each case and checks the exit status, 2 to block and 0 to allow.
set -uo pipefail
cd "$(dirname "$0")/.." || exit

hook=.claude/hooks/block-tmp-glob-rm.sh
fail=0

# json_string <text>: prints the text as a JSON string.
json_string() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\t'/\\t}"
  s="${s//$'\n'/\\n}"
  printf '"%s"' "$s"
}

# run_hook <json>: runs the hook on the JSON; sets status and err.
run_hook() {
  status=0
  err="$(printf '%s' "$1" | "$hook" 2>&1 >/dev/null)" || status=$?
}

# expect <block|allow> <command>: runs the hook on a Bash call of the command.
expect() {
  local want="$1" cmd="$2" code=0 shown="${2//$'\n'/\\n}"
  [[ "$want" == block ]] && code=2
  run_hook "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":$(json_string "$cmd")}}"
  if ((status == code)); then
    echo "ok: $want: $shown"
  else
    echo "FAIL: $want: $shown (exit $status, want $code)"
    fail=1
  fi
  if [[ "$want" == block && "$err" != *scratchpad* ]]; then
    echo "FAIL: the refusal of '$shown' does not name the scratchpad: $err"
    fail=1
  fi
}

# The acceptance criteria of #35.
expect block 'rm -f /tmp/x.*'
expect block 'rm -rf /tmp/foo*'
expect block 'cd /tmp && rm *.log'
expect block 'rm -f "$TMPDIR"/a*'
expect block 'make test; rm -f /private/tmp/x.[0-9]'
expect allow 'rm -f /tmp/exact-name.log'
expect allow 'rm -f /private/tmp/claude-501/-Users-x-proj/abcd-1234/scratchpad/x.*'
expect allow 'rm -rf build/*'
expect allow 'ls /tmp/*.log'
expect allow 'git status'

# More cases.
expect block 'sudo rm /tmp/*'
expect block 'rm -f /tmp/x.?'
expect block 'rm -rf ${TMPDIR}/build-*'
expect block 'rm -rf "${TMPDIR:?}"/*'
expect block '/bin/rm -f /tmp/x.*'
expect block 'cd /private/tmp; ls; rm -rf scrunch-*'
expect block 'cd "$TMPDIR" || exit; rm -f *.png'
expect block 'echo done
rm -f /tmp/x.*'
expect block 'true && rm -- /tmp/a*'
expect block 'if true; then rm -f /tmp/x.*; fi'
expect block 'rm -rf /private/tmp/claude-*/scratchpad/x'
expect allow 'rm -f "$TMPDIR"/exact.log'
expect allow 'rm -f /tmp/exact.log; rm -rf build/*'
expect allow 'cd /tmp && cd /Users/x/proj && rm *.log'
expect allow 'cd /private/tmp/claude-501/-Users-x-proj/abcd-1234/scratchpad && rm -f x.*'
expect allow 'grep -r "rm -f" scripts/*.sh'
expect allow 'echo "/tmp/*"'

# Other tools, and input the hook cannot read, are allowed.
run_hook '{"tool_name":"Write","tool_input":{"file_path":"/tmp/x.*","content":"rm -f /tmp/x.*"}}'
if ((status == 0)); then echo "ok: allow: a Write call"; else echo "FAIL: a Write call was blocked (exit $status)"; fail=1; fi
run_hook 'not json'
if ((status == 0)); then echo "ok: allow: input that is not JSON"; else echo "FAIL: input that is not JSON was blocked (exit $status)"; fail=1; fi

if ((fail)); then
  echo "Some hook cases failed."
  exit 1
fi
echo "All hook cases passed."
