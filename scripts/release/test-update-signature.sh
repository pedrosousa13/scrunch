#!/usr/bin/env bash
# Proves that an update that is unsigned, badly signed or changed after signing is rejected
# (#4). It runs Sparkle's own EdDSA check (sign_update --verify, the pinned Sparkle's tool) on
# a stand-in DMG and on an appcast from render-appcast.sh, both signed the way release.sh signs
# them, with a throwaway key made in a temporary folder. It never reads or writes the login
# keychain. The app holds the public half of the real key; Sparkle checks with it the same way.
# Usage: test-update-signature.sh [Sparkle bin folder]
#   Defaults to the tools of the last app build, in DerivedData under the build root.
set -euo pipefail
cd "$(dirname "$0")/../.."
source scripts/build-dir.sh

bin="${1:-$SCRUNCH_BUILD_ROOT/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin}"
sign_update="$bin/sign_update"
if [[ ! -x "$sign_update" ]]; then
  echo "test-update-signature.sh: $sign_update is missing; build the app first" >&2
  exit 1
fi

fail=0
pass() { echo "ok: $1"; }
flunk() { echo "FAIL: $1"; fail=1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# An EdDSA private key is 32 random bytes; sign_update reads it base64-encoded from a file.
head -c 32 /dev/urandom | base64 >"$tmp/release.key"
head -c 32 /dev/urandom | base64 >"$tmp/other.key"

# accepts <what> <key> <file> [signature]; rejects <what> <key> <file> [signature]
accepts() {
  if "$sign_update" --ed-key-file "$2" --verify "${@:3}" >/dev/null 2>&1; then pass "$1"; else flunk "$1: rejected"; fi
}
rejects() {
  if "$sign_update" --ed-key-file "$2" --verify "${@:3}" >/dev/null 2>&1; then flunk "$1: accepted"; else pass "$1"; fi
}

echo "--> The update archive"
head -c 200000 /dev/urandom >"$tmp/Scrunch-1.2.3.dmg"
signature="$("$sign_update" --ed-key-file "$tmp/release.key" -p "$tmp/Scrunch-1.2.3.dmg")"
other_signature="$("$sign_update" --ed-key-file "$tmp/other.key" -p "$tmp/Scrunch-1.2.3.dmg")"
accepts "an update signed with the release key is accepted" "$tmp/release.key" "$tmp/Scrunch-1.2.3.dmg" "$signature"
rejects "an update signed with another key is rejected" "$tmp/release.key" "$tmp/Scrunch-1.2.3.dmg" "$other_signature"
rejects "an unsigned update is rejected" "$tmp/release.key" "$tmp/Scrunch-1.2.3.dmg" ""
rejects "a malformed signature is rejected" "$tmp/release.key" "$tmp/Scrunch-1.2.3.dmg" "not-a-signature"
cp "$tmp/Scrunch-1.2.3.dmg" "$tmp/changed.dmg"
printf 'x' >>"$tmp/changed.dmg"
rejects "an update changed after signing is rejected" "$tmp/release.key" "$tmp/changed.dmg" "$signature"

echo "--> The appcast (the app requires a signed feed)"
# feed <name> <key or "unsigned">: the appcast for the stand-in DMG, signed as release.sh does.
feed() {
  scripts/release/render-appcast.sh 1.2.3 "$signature" "$(stat -f %z "$tmp/Scrunch-1.2.3.dmg")" \
    "Tue, 01 Dec 2026 12:00:00 +0000" >"$tmp/$1.xml"
  [[ "$2" == unsigned ]] || "$sign_update" --ed-key-file "$2" "$tmp/$1.xml" >/dev/null
  echo "$tmp/$1.xml"
}
accepts "a feed signed with the release key is accepted" "$tmp/release.key" "$(feed signed "$tmp/release.key")"
rejects "an unsigned feed is rejected" "$tmp/release.key" "$(feed unsigned unsigned)"
rejects "a feed signed with another key is rejected" "$tmp/release.key" "$(feed other "$tmp/other.key")"
changed="$(feed changed "$tmp/release.key")"
sed -i '' 's#https://github.com/pedrosousa13/scrunch/releases/download#https://example.com/evil#' "$changed"
rejects "a feed pointed at another download after signing is rejected" "$tmp/release.key" "$changed"

exit $fail
