#!/usr/bin/env bash
# Tests the release script's pure parts: the cask and the appcast it renders, and the
# preconditions it checks before building. Needs no keychain, no network and no build.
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

echo "--> The appcast matches the golden file"
golden=scripts/release/testdata/appcast-1.2.3.xml
signature="$(printf 'S%.0s' {1..86})=="
scripts/release/render-appcast.sh 1.2.3 "$signature" 4567890 "Tue, 01 Dec 2026 12:00:00 +0000" >"$tmp/appcast.xml"
if diff -u "$golden" "$tmp/appcast.xml"; then
  pass "appcast matches $golden"
else
  flunk "appcast differs from $golden"
fi
if xmllint --noout "$tmp/appcast.xml" 2>/dev/null; then pass "appcast is well-formed XML"; else flunk "appcast is not well-formed XML"; fi
for bad in "1.2.3 not-base64! 4567890" "1.2.3 $signature 12ab"; do
  # shellcheck disable=SC2086 # one argument per word
  if scripts/release/render-appcast.sh $bad "Tue, 01 Dec 2026 12:00:00 +0000" >/dev/null 2>&1; then
    flunk "render-appcast.sh took a bad signature or length: $bad"
  else
    pass "render-appcast.sh refuses: ${bad#1.2.3 }"
  fi
done


# A throwaway git repo holding just what the release script reads before it builds, so a test
# can dirty the tree without touching this one.
fixture() {
  local repo="$tmp/repo-$RANDOM"
  mkdir -p "$repo/scripts/release" "$repo/app"
  cp scripts/release.sh "$repo/scripts/"
  cp scripts/release/render-cask.sh scripts/release/render-appcast.sh scripts/release/sparkle.sh \
    "$repo/scripts/release/"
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

echo "--> The release script refuses without the Sparkle public key"
# Checked after the tools, so only where every tool is installed.
all_tools=1
for each in "${checked[@]}"; do command -v "$each" >/dev/null || all_tools=0; done
if [[ $all_tools -eq 0 ]]; then
  echo "skip: Sparkle public key (a release tool is not installed here)"
else
  # The empty-key refusal still guards against the key being removed from project.yml.
  sed -i '' 's/SPARKLE_PUBLIC_ED_KEY: .*/SPARKLE_PUBLIC_ED_KEY: ""/' "$repo/app/project.yml"
  git -C "$repo" -c user.name=test -c user.email=test@example.com commit -q -am "no key" --allow-empty
  refuses "empty Sparkle public key" "no Sparkle public key.*generate_keys --account barista -p" \
    "$repo/scripts/release.sh" 4.5.6 --local
  sed -i '' 's/SPARKLE_PUBLIC_ED_KEY: .*/SPARKLE_PUBLIC_ED_KEY: "REPLACE_ME"/' "$repo/app/project.yml"
  git -C "$repo" -c user.name=test -c user.email=test@example.com commit -q -am "bad key"
  refuses "malformed Sparkle public key" "SPARKLE_PUBLIC_ED_KEY .* is not an EdDSA public key" \
    "$repo/scripts/release.sh" 4.5.6 --local
fi

echo "--> Every Sparkle key and signing call names the barista keychain account"
# Stub generate_keys and sign_update record their arguments, one call per line, so the test
# needs no keychain and no build. Every call release.sh makes through sparkle.sh must carry
# --account barista: a call without it would use the default account, which holds no key.
stub="$tmp/sparkle-bin"
mkdir -p "$stub"
stub_key="$(printf 'K%.0s' {1..43})="
cat >"$stub/generate_keys" <<STUB
#!/bin/bash
echo "generate_keys \$* " >>"$stub/calls"
echo "$stub_key"
STUB
cat >"$stub/sign_update" <<'STUB'
#!/bin/bash
echo "sign_update $* " >>"$(dirname "$0")/calls"
[[ " $* " != *" -p "* ]] || echo "sig=="
STUB
chmod +x "$stub/generate_keys" "$stub/sign_update"
echo stand-in >"$tmp/Scrunch-1.2.3.dmg"
if scripts/release/sparkle.sh "$stub" check-key "$stub_key" >/dev/null \
  && [[ "$(scripts/release/sparkle.sh "$stub" sign-update "$tmp/Scrunch-1.2.3.dmg")" == "sig==" ]] \
  && scripts/release/sparkle.sh "$stub" sign-appcast "$tmp/appcast.xml" >/dev/null; then
  pass "sparkle.sh checks the key and signs the DMG and the appcast"
else
  flunk "sparkle.sh failed with stub tools"
fi
# The key check, signing and verifying the DMG, signing and verifying the appcast.
calls=0
[[ ! -f "$stub/calls" ]] || calls="$(wc -l <"$stub/calls" | tr -d ' ')"
if [[ "$calls" -eq 5 ]]; then
  pass "sparkle.sh made 5 tool calls"
else
  flunk "sparkle.sh made ${calls:-0} tool calls, not 5"
fi
if [[ ! -s "$stub/calls" ]]; then
  flunk "no Sparkle call was recorded"
elif without_account="$(grep -v -- ' --account barista ' "$stub/calls")"; then
  flunk "a Sparkle call without --account barista: $without_account"
else
  pass "every Sparkle call carries --account barista"
fi
refuses "keychain key other than SPARKLE_PUBLIC_ED_KEY" "account barista.*is not SPARKLE_PUBLIC_ED_KEY" \
  scripts/release/sparkle.sh "$stub" check-key "$(printf 'L%.0s' {1..43})="
# The stubs prove sparkle.sh; this proves release.sh calls Sparkle's tools only through it. The
# one other use of the bin folder is the check that each tool exists.
direct_calls="$(grep -nE 'sparkle_bin\}?/' scripts/release.sh | grep -vE '^[0-9]+:[[:space:]]*#' \
  | grep -vF '[[ -x "$sparkle_bin/$tool" ]] || die "Sparkle'"'"'s $tool is missing from $sparkle_bin"')" || true
if [[ -n "$direct_calls" ]]; then
  flunk "release.sh calls a Sparkle tool directly, not through sparkle.sh: $direct_calls"
else
  pass "release.sh calls Sparkle's tools only through sparkle.sh"
fi

exit $fail
