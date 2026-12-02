#!/usr/bin/env bash
# Claude Code PreToolUse hook for the Bash tool (#35): refuses a command that runs rm with a
# glob (*, ? or [) on a path in a shared temp folder (/tmp, /private/tmp or $TMPDIR), unless
# the path is inside a session scratchpad (/private/tmp/claude-*/.../scratchpad/). Other
# sessions on this machine keep their files there too, and a glob deletes theirs as well.
#
# Reads the hook's JSON on stdin. Exits 2 with a message on stderr to block, 0 otherwise.
# It is a heuristic on the command text: it splits the command at ; && || | & ( ) and newlines,
# follows a cd into a temp folder for relative globs, and strips quotes from each word.
# It fails open: input it cannot read, and calls of other tools, are allowed. The hook is a
# guard against a slip, not a sandbox, and must never stop an agent from working.
set -uo pipefail

input="$(cat)"
# plutil ships with macOS and reads JSON; jq does not ship with every macOS.
field() { printf '%s' "$input" | plutil -extract "$1" raw -o - - 2>/dev/null; }
[[ "$(field tool_name)" == Bash ]] || exit 0
command="$(field tool_input.command)" || exit 0

# Words that may come before the command name.
prefix_word() {
  case "$1" in
    sudo | command | builtin | exec | env | nice | nohup | time | then | do | else | '!' | -* | *=*) return 0 ;;
  esac
  return 1
}

# unquote <word>: the word without quotes, with ${TMPDIR...} written as $TMPDIR.
unquote() {
  local w="$1"
  w="${w//\"/}"
  w="${w//\'/}"
  while [[ "$w" =~ ^(.*)\$\{TMPDIR[^}]*\}(.*)$ ]]; do
    w="${BASH_REMATCH[1]}\$TMPDIR${BASH_REMATCH[2]}"
  done
  printf '%s' "$w"
}

has_glob() { [[ "$1" == *[\*\?\[]* ]]; }

# in_scratchpad <path>: the path is inside a session scratchpad, with no glob before it.
in_scratchpad() {
  local p="$1/"
  [[ "$p" == /private/tmp/claude-*/scratchpad/* || "$p" == /tmp/claude-*/scratchpad/* ]] || return 1
  [[ "$p" != *..* ]] || return 1
  ! has_glob "${p%%/scratchpad/*}"
}

# in_temp <path>: the path is in a shared temp folder, and not in a scratchpad.
in_temp() {
  local p="$1"
  in_scratchpad "$p" && return 1
  case "$p" in
    /tmp | /tmp/* | /private/tmp | /private/tmp/* | '$TMPDIR' | '$TMPDIR'*) return 0 ;;
  esac
  [[ -n "${TMPDIR:-}" && "$p" == "${TMPDIR%/}"/* ]]
}

block() {
  cat >&2 <<MSG
Blocked: \`rm $1\` deletes files by a glob in a shared temp folder. Other sessions on this
machine keep their files there, and the glob deletes theirs too. Put your temp files in your
session scratchpad (or your own \`mktemp -d\` directory), and delete them by exact name.
MSG
  exit 2
}

set -f
in_temp_dir=0
segments="$command"
for sep in '&&' '||' ';' '|' '&' '(' ')' '`'; do
  segments="${segments//"$sep"/$'\n'}"
done
while IFS= read -r segment; do
  read -ra words <<<"$segment"
  ((${#words[@]})) || continue
  i=0
  while ((i < ${#words[@]})) && prefix_word "${words[i]}"; do ((i++)); done
  ((i < ${#words[@]})) || continue
  name="${words[i]}"
  if [[ "$name" == cd ]]; then
    target="$(unquote "${words[i + 1]:-}")"
    if in_temp "$target"; then in_temp_dir=1; else in_temp_dir=0; fi
    continue
  fi
  [[ "${name##*/}" == rm ]] || continue
  options=1
  for word in "${words[@]:i+1}"; do
    if ((options)) && [[ "$word" == -- ]]; then options=0; continue; fi
    if ((options)) && [[ "$word" == -* ]]; then continue; fi
    path="$(unquote "$word")"
    has_glob "$path" || continue
    if in_temp "$path"; then block "$word"; fi
    if ((in_temp_dir)) && [[ "$path" != /* && "$path" != '$'* && "$path" != '~'* ]]; then
      block "$word"
    fi
  done
done <<<"$segments"
exit 0
