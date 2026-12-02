#!/usr/bin/env bash
# Tests the Claude Code hook that refuses a glob delete in the shared temp folders (#35):
# feeds it PreToolUse JSON for each case and checks the exit status, 2 to block and 0 to allow.
# No -e: a case that fails must not stop the run, so every case reports its result.
set -uo pipefail
cd "$(dirname "$0")/.." || exit

hook=.claude/hooks/block-tmp-glob-rm.sh
# The cases must not depend on this machine's temp folder: the hook also treats a path in the
# TMPDIR it runs with as a temp path.
export TMPDIR=/nonexistent-tmpdir/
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

# expect_input <block|allow> <label> <hook input>: runs the hook on the input and checks that
# it blocks (exit 2, with a message that names the scratchpad) or allows (exit 0).
expect_input() {
  local want="$1" label="$2" code=0 status=0 err
  [[ "$want" == block ]] && code=2
  err="$(printf '%s' "$3" | "$hook" 2>&1 >/dev/null)" || status=$?
  if ((status != code)); then
    echo "FAIL: $want: $label (exit $status, want $code)"
    fail=1
  elif [[ "$want" == block && "$err" != *scratchpad* ]]; then
    echo "FAIL: $want: $label: the refusal does not name the scratchpad: $err"
    fail=1
  else
    echo "ok: $want: $label"
  fi
}

# expect <block|allow> <command>: runs the hook on a Bash call of the command.
expect() {
  expect_input "$1" "${2//$'\n'/\\n}" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":$(json_string "$2")}}"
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

# More forms of rm, paths and separators.
expect block 'sudo rm /tmp/*'
expect block 'rm -f /tmp/x.?'
expect block 'rm -rf ${TMPDIR}/build-*'
expect block 'rm -rf "${TMPDIR:?}"/*'
expect block 'rm -f $TMPDIR/x*'
expect block 'rm -f ${TMPDIR}/x*'
expect block 'rm -f "$TMPDIR"x*'
expect block '/bin/rm -f /tmp/x.*'
expect block 'echo done
rm -f /tmp/x.*'
expect block 'true && rm -- /tmp/a*'
expect block 'if true; then rm -f /tmp/x.*; fi'
expect block 'rm -rf /private/tmp/claude-*/scratchpad/x'
expect block 'rm -f /var/folders/ab/cd123/T/x*'
expect block 'rm -f /private/var/folders/ab/cd123/T/x*'
expect allow 'rm -f "$TMPDIR"/exact.log'
expect allow 'rm -f /tmp/exact.log; rm -rf build/*'
expect allow 'rm -f $TMPDIR_FOO/x*'
expect allow 'rm -f /tmp/x\*'

# Quotes: text in quotes is not a command, and a quoted glob does not expand.
expect block 'rm -f "/tmp/x"*'
expect block 'rm -f /tmp/"x"*'
expect allow 'rm -f "/tmp/x*"'
expect allow 'echo "a; rm -f /tmp/x*"'
expect allow 'git commit -m "fix (rm /tmp/x*)"'
expect allow "gh pr create --body 'see rm -f /tmp/x.*'"
expect allow 'grep -r "rm -f" scripts/*.sh'
expect allow 'echo "/tmp/*"'
expect allow 'git commit -m "Clean up
rm -f /tmp/x*"'
expect block 'rm -f \
  /tmp/x*'

# A cd or pushd into a temp folder makes a relative glob a temp path, inside its group only.
expect block 'cd /private/tmp; ls; rm -rf scrunch-*'
expect block 'cd "$TMPDIR" || exit; rm -f *.png'
expect block '(cd /tmp && rm *.log)'
expect block 'pushd /tmp && rm *'
expect block 'rm -rf /private/tmp*'
expect block 'rm -rf /private/tm?/x'
expect block 'rm -rf /tm[p]/x'
expect allow '(cd /tmp && ls); rm build/*'
expect allow 'pushd /tmp; popd; rm -f *.o'
expect allow 'cd /tmp && cd /Users/x/proj && rm *.log'
expect allow 'cd /private/tmp/claude-501/-Users-x-proj/abcd-1234/scratchpad && rm -f x.*'

# Other tools, and input the hook cannot read, are allowed.
expect_input allow 'a Write call' '{"tool_name":"Write","tool_input":{"file_path":"/tmp/x.*","content":"rm -f /tmp/x.*"}}'
expect_input allow 'input that is not JSON' 'not json'

if ((fail)); then
  echo "Some hook cases failed."
  exit 1
fi
echo "All hook cases passed."
