#!/usr/bin/env bash
# Tests scripts/check-line-width.sh (#56) end to end: each case builds a throwaway git repo with
# a base commit on main (as origin/main) and a branch that adds lines, runs the check in it and
# checks the exit status and the file:line (N chars) message.
# No -e: a case that fails must not stop the run, so every case reports its result.
set -uo pipefail
cd "$(dirname "$0")/.." || exit

check="$PWD/scripts/check-line-width.sh"
fail=0
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

long_prose="$(printf 'word %.0s' {1..22})" # 110 characters
long_code="let value = [$(printf '1, %.0s' {1..40})1]"

# new_repo: makes an empty repo in $repo with a base commit on main, recorded as origin/main,
# and checks out a branch from it.
n=0
new_repo() {
  n=$((n + 1))
  repo="$tmp/repo$n"
  mkdir -p "$repo"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.email test@example.com
  git -C "$repo" config user.name test
  git -C "$repo" commit -q --allow-empty -m base
  git -C "$repo" update-ref refs/remotes/origin/main HEAD
  git -C "$repo" checkout -q -b branch
}

# add <file> <line...>: appends the lines to the file in $repo and commits them.
add() {
  local file="$1"
  shift
  mkdir -p "$(dirname "$repo/$file")"
  printf '%s\n' "$@" >>"$repo/$file"
  git -C "$repo" add "$file"
  git -C "$repo" commit -q -m "add $file"
}

# expect <pass|fail> <label> [message...]: runs the check in $repo, with the base ref in $base
# when it is set, and checks its exit status, and on fail that the output has each message.
base=""
expect() {
  local want="$1" label="$2" out status=0 msg
  shift 2
  out="$(cd "$repo" && "$check" ${base:+"$base"} 2>&1)" || status=$?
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
add Sources/A.swift 'struct A {}' "/// $long_prose"
expect fail "long added Swift doc comment" "Sources/A.swift:2 (114 chars)"

new_repo
add engine/src/lib.rs "//! $long_prose" "fn a() {}" "    // $long_prose"
expect fail "long added Rust comments" "engine/src/lib.rs:1 (114 chars)" "engine/src/lib.rs:3 (117 chars)"

new_repo
add scripts/a.sh "#!/usr/bin/env bash" "  # $long_prose"
expect fail "long added shell comment" "scripts/a.sh:2 (114 chars)"

new_repo
add Sources/B.swift "$long_code" "// short comment"
add engine/src/b.rs "$long_code"
expect pass "long added code lines"

new_repo
add engine/src/c.rs "#[cfg_attr(feature = \"a\", derive($(printf 'Trait, %.0s' {1..15})Debug))]"
add Sources/G.swift "#if $(printf 'FLAG_A && %.0s' {1..10})FLAG_B"
expect pass "long Rust attribute and Swift #if lines"

new_repo
add docs/a.md "# Title" "" "$long_prose"
expect fail "long added Markdown line" "docs/a.md:3 (110 chars)"

new_repo
add "docs/sp ace.md" "$long_prose"
expect fail "a long line in a file name with a space" "docs/sp ace.md:1 (110 chars)"

new_repo
add docs/a.md "short"
add 'docs/q"uote.md' "$long_prose"
add 'docs/back\slash.md' "short" "$long_prose"
add "docs/tab"$'\t'"name.md" "$long_prose"
expect fail "long lines in file names that git quotes" 'docs/q"uote.md:1 (110 chars)' \
  'docs/back\slash.md:2 (110 chars)' "docs/tab"$'\t'"name.md:1 (110 chars)"

new_repo
add docs/crlf.md "$(printf 'x%.0s' {1..100})"$'\r'
expect pass "a 100-character line that ends with CRLF"
add docs/crlf.md "$long_prose"$'\r'
expect fail "lines that end with CRLF" "docs/crlf.md:2 (110 chars)"

url="https://github.com/pedrosousa13/scrunch/blob/main/docs/agents/loop-environment.md#checks-under-load-and-timing"
new_repo
add docs/b.md "See [the checks]($url)." "- $url"
add Sources/C.swift "// See $url"
expect pass "lines that are mostly a URL"

new_repo
add docs/c.md "$long_prose https://example.com/a"
expect fail "long prose with a short URL" "docs/c.md:1 (132 chars)"

new_repo
add docs/d.md "| Step | What it does |" "| --- | --- |" "| Timing | $long_prose |"
expect pass "long Markdown table row"

new_repo
add docs/e.md "Run this:" "" "\`\`\`bash" "$long_code" "\`\`\`" "" "~~~" "$long_prose" "~~~"
expect pass "long lines in fenced code blocks"
add docs/e.md "$long_prose"
expect fail "long prose after the fences" "docs/e.md:10 (110 chars)"

new_repo
add ACKNOWLEDGEMENTS.md "Used by: $long_prose"
expect pass "long lines in the generated ACKNOWLEDGEMENTS.md"
add docs/g.md "$long_prose"
expect fail "long lines beside ACKNOWLEDGEMENTS.md" "docs/g.md:1 (110 chars)"

new_repo
git -C "$repo" checkout -q main
add docs/f.md "$long_prose" "short"
add Sources/D.swift "// $long_prose"
git -C "$repo" update-ref refs/remotes/origin/main HEAD
git -C "$repo" checkout -q -b branch2
add docs/f.md "another short line"
add Sources/D.swift "struct D {}"
expect pass "long lines already at the base"

new_repo
git -C "$repo" checkout -q main
add docs/old.md "$long_prose" "short"
git -C "$repo" update-ref refs/remotes/origin/main HEAD
git -C "$repo" checkout -q -b branch3
git -C "$repo" mv docs/old.md docs/new.md
git -C "$repo" commit -q -m "rename"
expect pass "a renamed file with long lines already at the base"
add docs/new.md "$long_prose"
expect fail "a long line added to a renamed file" "docs/new.md:3 (110 chars)"

new_repo
git -C "$repo" checkout -q --orphan unrelated
git -C "$repo" commit -q --allow-empty -m unrelated
git -C "$repo" update-ref refs/remotes/origin/main HEAD
git -C "$repo" checkout -q branch
add Sources/E.swift "// $long_prose"
expect pass "no merge-base with the base"

new_repo
add Sources/H.swift "struct H {}"
base=no-such-ref
expect fail "a base ref that does not resolve" "no-such-ref"
base=""

new_repo
add Sources/F.swift "// $long_prose"
git -C "$repo" update-ref refs/remotes/origin/main HEAD
expect pass "HEAD is the base"
base=main
expect fail "a base ref given as the argument" "Sources/F.swift:1 (113 chars)"
base=""

exit "$fail"
