#!/usr/bin/env bash
# Tests scripts/check-competitor-names.sh (#89) end to end: each case builds a throwaway git repo,
# runs the check in it and checks the exit status and the file:line messages. The real names
# cannot be written here, so the check runs with COMPETITOR_NAME_HASHES set to the hash of a
# stand-in word, "frobnicate". Last, the check runs with its stored hashes on this repo.
# No -e: a case that fails must not stop the run, so every case reports its result.
set -uo pipefail
cd "$(dirname "$0")/.." || exit

check="$PWD/scripts/check-competitor-names.sh"
fail=0
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# SHA-256 of "frobnicate".
stand_in="10:cde678a6c18122c91c2add27c74645ac46eef06121d47f3b0fe7a334b735dbcf"

n=0
new_repo() {
  n=$((n + 1))
  repo="$tmp/repo$n"
  mkdir -p "$repo"
  git -C "$repo" init -q -b main
}

# add <file> <line...>: writes the lines to the file in $repo and adds it to the index.
add() {
  local file="$1"
  shift
  mkdir -p "$(dirname "$repo/$file")"
  printf '%s\n' "$@" >"$repo/$file"
  git -C "$repo" add "$file"
}

# expect <pass|fail> <label> [message...]: runs the check in $repo with the stand-in hash and
# checks its exit status, and on fail that the output has each message.
expect() {
  local want="$1" label="$2" out status=0 msg
  shift 2
  out="$(cd "$repo" && COMPETITOR_NAME_HASHES="$stand_in" "$check" 2>&1)" || status=$?
  if [[ "$want" == pass && "$status" -ne 0 ]] || [[ "$want" == fail && "$status" -eq 0 ]]; then
    echo "FAIL: $label: exit $status, expected $want; output: $out"
    fail=1
    return
  fi
  for msg in "$@"; do
    if [[ "$out" != *"$msg"* ]]; then
      echo "FAIL: $label: output does not have '$msg': $out"
      fail=1
      return
    fi
  done
  echo "ok: $label"
}

new_repo
add docs/a.md "# Notes" "" "Scrunch against competitor A and competitor B."
expect pass "no name"

new_repo
add docs/a.md "# Notes" "" "Scrunch against Frobnicate."
expect fail "a name" "docs/a.md:3"

new_repo
add src/a.rs "const CLI: &str = \"/Applications/FROBNICATE.app\";" "fn a() {}" \
  "let x = run_frobnicateCli();"
add docs/b.md "See https://example.com/xfrobnicatex/core."
expect fail "a name in any case, in identifiers, paths and URLs" "src/a.rs:1" "src/a.rs:3" \
  "docs/b.md:1"

new_repo
add docs/a.md "nothing here"
add "docs/Frobnicate notes.md" "nothing here"
expect fail "a name in a file path" "docs/Frobnicate notes.md (path)"

new_repo
add docs/a.md "frob nicate, frob-nicate, frobnicat"
expect pass "parts of a name"

new_repo
add docs/a.md "nothing here"
printf '%s\n' "Frobnicate" >"$repo/untracked.md"
expect pass "a name in an untracked file"

new_repo
add docs/a.md "nothing here"
printf 'x\0Frobnicate\n' >"$repo/blob.bin"
git -C "$repo" add blob.bin
expect pass "a name in a binary file"

new_repo
add docs/a.md "nothing here"
printf '%s\n' "Frobnicate" >>"$repo/docs/a.md"
expect fail "a name in an unstaged change to a tracked file" "docs/a.md:2"

if out="$("$check" 2>&1)"; then
  echo "ok: this repo names no competitor"
else
  echo "FAIL: this repo names a competitor: $out"
  fail=1
fi

exit "$fail"
