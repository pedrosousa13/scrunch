#!/usr/bin/env bash
# Claude Code PreToolUse hook for the Bash tool (#35): refuses a command that runs rm with a
# glob (*, ? or [) on a path in a shared temp folder (/tmp, /private/tmp, $TMPDIR or
# /var/folders/*/*/T), unless the path is inside a session scratchpad
# (/private/tmp/claude-*/.../scratchpad/). Other sessions on this machine keep their files
# there too, and a glob deletes theirs as well.
#
# Reads the hook's JSON on stdin. Exits 2 with a message on stderr to block, 0 otherwise.
# It reads the command text the way the shell splits it, roughly: words split at blanks, and
# commands at ; & | ( ) ` and newlines, but only outside quotes. Quotes and backslashes are
# removed from a word, and a glob character counts only where it is not quoted or escaped:
# rm -f "/tmp/x"* is blocked, while rm -f "/tmp/x*" and rm -f /tmp/x\* are allowed, as they
# delete one file with that exact name. A cd or pushd into a temp folder makes a relative glob
# a temp path, until the next cd, popd or the end of the ( ) group it is in.
#
# It fails open: input it cannot read, and calls of other tools, are allowed. The hook is a
# guard against a slip, not a sandbox, and must never stop an agent from working.
#
# Known gaps, not caught: a command in a string run by another shell (bash -c "...", eval);
# a loop (for f in /tmp/x*; do rm "$f"; done); find ... -delete; xargs rm; a command
# substitution inside double quotes. And the text of a here-document is read as commands, so
# one that mentions such an rm is blocked.
set -uo pipefail
# Byte-wise string indexing: fast on long commands, and any byte is a character.
export LC_ALL=C

input="$(cat)"
# plutil ships with macOS and reads JSON; jq does not ship with every macOS.
field() { printf '%s' "$input" | plutil -extract "$1" raw -o - - 2>/dev/null; }
[[ "$(field tool_name)" == Bash ]] || exit 0
command="$(field tool_input.command)" || exit 0

# Words that can come before the command name, and that the check skips.
skippable_word() {
  case "$1" in
    sudo | command | builtin | exec | env | nice | nohup | time | then | do | else | '!' | '{' | -* | *=*) return 0 ;;
  esac
  return 1
}

has_glob() { [[ "$1" == *[\*\?\[]* ]]; }

# in_scratchpad <path>: the path is inside a session scratchpad, with no glob before it.
in_scratchpad() {
  local p="$1/"
  [[ "$p" == /private/tmp/claude-*/scratchpad/* || "$p" == /tmp/claude-*/scratchpad/* ]] || return 1
  [[ "$p" != *..* ]] || return 1
  ! has_glob "${p%%/scratchpad/*}"
}

# in_temp <path>: the path is in a shared temp folder, and not in a scratchpad. A variable in
# the path is written as ${NAME}.
in_temp() {
  local p="$1" head root
  in_scratchpad "$p" && return 1
  # A glob in the temp folder's own name (/private/tmp*, /tm?/x) can match the folder itself.
  if has_glob "$p"; then
    head="${p%%[\*\?\[]*}"
    if [[ "$head" == /?* ]]; then
      for root in /tmp/ /private/tmp/ /var/folders/ /private/var/folders/; do
        [[ "$root" == "$head"* ]] && return 0
      done
    fi
  fi
  case "$p" in
    /tmp | /tmp/* | /private/tmp | /private/tmp/* | '${TMPDIR}'*) return 0 ;;
    /var/folders/*/*/T | /var/folders/*/*/T/* | /private/var/folders/*/*/T | /private/var/folders/*/*/T/*) return 0 ;;
  esac
  [[ -n "${TMPDIR:-}" && "$p" == "${TMPDIR%/}"/* ]]
}

block() {
  cat >&2 <<MSG
Blocked: \`rm $1\` deletes files by a glob in a shared temp folder. Other sessions on this
machine keep their files there, and the glob deletes theirs too. Put your temp files only in
your session scratchpad, and delete them by exact name.
MSG
  exit 2
}

# The words of the current command, and for each whether it has an unquoted glob (1 or 0).
words=()
globs=()
word=""
glob=0
started=0
# Whether the working directory is a temp folder, and the values saved by ( and pushd.
in_temp_dir=0
groups=""
pushed=""

end_word() {
  if ((started)); then
    words+=("$word")
    globs+=("$glob")
  fi
  word=""
  glob=0
  started=0
}

check_command() {
  local n=${#words[@]} i=0 j name arg options=1
  while ((i < n)) && skippable_word "${words[i]}"; do ((i++)); done
  ((i < n)) || return 0
  name="${words[i]}"
  case "$name" in
    cd | pushd)
      [[ "$name" == pushd ]] && pushed+="$in_temp_dir"
      if in_temp "${words[i + 1]:-}"; then in_temp_dir=1; else in_temp_dir=0; fi
      return 0
      ;;
    popd)
      if [[ -n "$pushed" ]]; then
        in_temp_dir="${pushed:${#pushed}-1}"
        pushed="${pushed%?}"
      fi
      return 0
      ;;
  esac
  [[ "${name##*/}" == rm ]] || return 0
  for ((j = i + 1; j < n; j++)); do
    arg="${words[j]}"
    if ((options)) && [[ "$arg" == -- ]]; then options=0; continue; fi
    if ((options)) && [[ "$arg" == -* ]]; then continue; fi
    ((globs[j])) || continue
    if in_temp "$arg"; then block "$arg"; fi
    if ((in_temp_dir)) && [[ "$arg" != /* && "$arg" != '$'* && "$arg" != '~'* ]]; then
      block "$arg"
    fi
  done
}

end_command() {
  end_word
  ((${#words[@]})) && check_command
  words=()
  globs=()
}

# read_variable: at $line[i], just after a $; adds the variable to the word as ${NAME}.
read_variable() {
  local next="${line:i:1}" rest inner name
  started=1
  if [[ "$next" == '{' ]]; then
    rest="${line:i+1}"
    inner="${rest%%\}*}"
    if [[ "$inner" == "$rest" ]]; then word+='$'; return; fi
    name="${inner%%[!A-Za-z0-9_]*}"
    word+="\${$name}"
    i=$((i + ${#inner} + 2))
  elif [[ "$next" == [A-Za-z_] ]]; then
    rest="${line:i}"
    name="${rest%%[!A-Za-z0-9_]*}"
    word+="\${$name}"
    i=$((i + ${#name}))
  elif [[ "$next" == [0-9\?\*@#\$\!-] ]]; then
    word+="\$$next"
    i=$((i + 1))
  else
    word+='$'
  fi
}

[[ "$command" == *rm* ]] || exit 0

# scan_line: reads the words and commands of $line, one character at a time. Bash 3.2 takes
# time in proportion to the string's length to index it, so the command is scanned one line at
# a time. Sets joined when the line ends in a backslash, which joins it to the next line.
scan_line() {
  local c length=${#line}
  i=0
  joined=0
  while ((i < length)); do
    c="${line:i:1}"
    i=$((i + 1))
    scan_char
  done
}

scan_char() {
  if [[ "$quote" == "'" ]]; then
    if [[ "$c" == "'" ]]; then quote=""; else word+="$c"; fi
    return
  fi
  if [[ "$c" == '\' ]]; then
    # An escaped newline joins two lines; any other escaped character is literal.
    if ((i < ${#line})); then word+="${line:i:1}"; started=1; else joined=1; fi
    i=$((i + 1))
    return
  fi
  if [[ "$c" == '$' ]]; then
    read_variable
    return
  fi
  if [[ "$quote" == '"' ]]; then
    if [[ "$c" == '"' ]]; then quote=""; else word+="$c"; fi
    return
  fi
  case "$c" in
    "'" | '"') quote="$c"; started=1 ;;
    ' ' | $'\t') end_word ;;
    ';' | '&' | '|' | '`') end_command ;;
    '(') end_command; groups+="$in_temp_dir" ;;
    ')')
      end_command
      if [[ -n "$groups" ]]; then
        in_temp_dir="${groups:${#groups}-1}"
        groups="${groups%?}"
      fi
      ;;
    '*' | '?' | '[') word+="$c"; glob=1; started=1 ;;
    *) word+="$c"; started=1 ;;
  esac
}

quote=""
while IFS= read -r line; do
  scan_line
  # The newline at the end of the line: part of a quoted word, or the end of a command.
  if ((joined)); then
    continue
  elif [[ -n "$quote" ]]; then
    word+=$'\n'
  else
    end_command
  fi
done <<<"$command"
end_command
exit 0
