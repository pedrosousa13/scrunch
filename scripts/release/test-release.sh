#!/usr/bin/env bash
# Tests the release script's pure parts: the cask it renders, and the preconditions it checks
# before building. Needs no keychain, no network and no build.
set -euo pipefail
cd "$(dirname "$0")/../.."

fail=0
pass() { echo "ok: $1"; }
flunk() { echo "FAIL: $1"; fail=1; }

echo "--> The cask matches the golden file"
golden=scripts/release/testdata/scrunch-1.2.3.rb
sha=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
scripts/release/render-cask.sh 1.2.3 "$sha" >"$tmp/scrunch.rb"
if diff -u "$golden" "$tmp/scrunch.rb"; then
  pass "cask matches $golden"
else
  flunk "cask differs from $golden"
fi
if command -v ruby >/dev/null; then
  if ruby -c "$tmp/scrunch.rb" >/dev/null; then pass "cask parses as Ruby"; else flunk "cask does not parse as Ruby"; fi
fi


# A throwaway git repo holding just what the release script reads before it builds, so a test
# can dirty the tree without touching this one.
fixture() {
  local repo="$tmp/repo-$RANDOM"
  mkdir -p "$repo/scripts/release" "$repo/app"
  cp scripts/release.sh "$repo/scripts/"
  cp scripts/release/render-cask.sh "$repo/scripts/release/"
  cp app/project.yml "$repo/app/"
  git -C "$repo" init -q
  git -C "$repo" add -A
  git -C "$repo" -c user.name=test -c user.email=test@example.com commit -q -m fixture
  echo "$repo"
}

# refuses <what> <message regex> <command...>: the command exits non-zero and says why.
refuses() {
  local what="$1" message="$2" out
  shift 2
  if out="$("$@" 2>&1)"; then
    flunk "$what: exited 0"
  elif ! grep -qE -- "$message" <<<"$out"; then
    flunk "$what: expected /$message/, got: $out"
  else
    pass "$what"
  fi
}

echo "--> The release script refuses before building"
repo="$(fixture)"
refuses "no version" "Usage" "$repo/scripts/release.sh"
refuses "bad version format" "version must look like" "$repo/scripts/release.sh" v0.1
refuses "unknown flag" "unknown option" "$repo/scripts/release.sh" 0.1.0 --publish
sed -i '' 's/MARKETING_VERSION: .*/MARKETING_VERSION: "4.5.6"/' "$repo/app/project.yml"
git -C "$repo" -c user.name=test -c user.email=test@example.com commit -q -am "4.5.6"
refuses "version other than MARKETING_VERSION" "does not match MARKETING_VERSION 4.5.6" \
  "$repo/scripts/release.sh" 4.5.7 --local
echo dirt >"$repo/dirt"
refuses "dirty tree" "uncommitted changes" "$repo/scripts/release.sh" 4.5.6 --local
refuses "--allow-dirty when publishing" "--allow-dirty only works with --local" \
  "$repo/scripts/release.sh" 4.5.6 --allow-dirty

# A PATH holding every command on this one, from which a test hides one tool at a time. ln
# keeps the first command of each name, as PATH lookup would, and complains about the rest.
bin="$tmp/bin"
mkdir -p "$bin"
IFS=: read -ra dirs <<<"$PATH"
for dir in "${dirs[@]}"; do
  [[ -d "$dir" ]] && ln -s "$dir"/* "$bin"/ 2>/dev/null || true
done
# without <tool> <command...>: runs the command with that PATH, less the tool.
# shellcheck disable=SC2329 # called through refuses
without() {
  local tool="$1" link="" status=0
  shift
  # A tool that is not installed is already hidden: nothing to remove or put back.
  if [[ -L "$bin/$tool" ]]; then
    link="$(readlink "$bin/$tool")"
    rm "$bin/$tool"
  fi
  PATH="$bin" "$@" || status=$?
  [[ -z "$link" ]] || ln -s "$link" "$bin/$tool"
  return "$status"
}

# release.sh checks its tools in this order, gh last. Hiding one only proves its check when
# every tool checked before it is here; otherwise the test would pass on an earlier miss.
read -ra checked <<<"$(sed -n '/^tools=(/,/)/p' scripts/release.sh | tr -d '()' | sed 's/^tools=//' | tr '\n' ' ')"
checked+=(gh)
# missing_tool_test <tool> <release.sh args...>
missing_tool_test() {
  local tool="$1" each
  shift
  for each in "${checked[@]}"; do
    if ! command -v "$each" >/dev/null; then
      echo "skip: missing $tool (${each##*/} is not installed here)"
      return
    fi
    [[ "$each" != "$tool" ]] || break
  done
  refuses "missing $tool" "$tool is missing" without "$tool" "$repo/scripts/release.sh" "$@"
}

rm "$repo/dirt"
for tool in xcodegen cargo hdiutil file; do
  missing_tool_test "$tool" 4.5.6 --local
done
missing_tool_test gh 4.5.6

exit $fail
