#!/usr/bin/env bash
# Asserts the app runs in the App Sandbox with no network access, and that the decoder helper,
# which parses untrusted image bytes, has the App Sandbox and no other entitlement at all.
# Usage: check-entitlements.sh [Scrunch.app]
#   With no argument, checks the entitlements files in the source tree.
#   With an app, checks the signed app and the helper embedded in it.
set -euo pipefail
cd "$(dirname "$0")/.."

fail=0
plist="$(mktemp)"
trap 'rm -f "$plist"' EXIT

# Prints the entitlement keys of an .entitlements file or a signed bundle, one per line, and
# "sandbox=true" when the App Sandbox is on. Fails when there is nothing to read.
keys() {
  rm -f "$plist"
  if [[ -d "$1" ]]; then
    codesign -d --entitlements "$plist" --xml "$1" 2>/dev/null || return 1
  else
    cp "$1" "$plist" || return 1
  fi
  /usr/bin/python3 -I -c '
import plistlib, sys
entitlements = plistlib.load(open(sys.argv[1], "rb"))
print("\n".join(entitlements))
if entitlements.get("com.apple.security.app-sandbox") is True:
    print("sandbox=true")
' "$plist"
}

# check <target> <offending key regex> [allowed key]: the App Sandbox must be on, and no key
# but the allowed one may match the offending regex.
check() {
  local target="$1" offending="$2" allowed="${3:-}" all ok=1
  if ! all="$(keys "$target" 2>/dev/null)"; then
    echo "FAIL: $target: missing, unsigned or unreadable entitlements"
    fail=1
    return
  fi
  if ! grep -qx "sandbox=true" <<<"$all"; then
    echo "FAIL: $target: com.apple.security.app-sandbox is not true"
    ok=0
  fi
  while read -r key; do
    if [[ -n "$key" ]]; then
      echo "FAIL: $target: $key must not be present"
      ok=0
    fi
  done < <(grep -v -x -F -e "sandbox=true" -e "$allowed" <<<"$all" | grep -E "$offending" || true)
  if [[ $ok -eq 1 ]]; then
    echo "entitlements ok: $target"
  else
    fail=1
  fi
}

# The app: no network access.
app_offending='^com\.apple\.security\.network\.'
# The helper: an allowlist of one. Any key but the App Sandbox is offending.
helper_offending='^.'
helper_allowed='com.apple.security.app-sandbox'

if [[ $# -eq 0 ]]; then
  check app/Scrunch/Scrunch.entitlements "$app_offending"
  check app/Decoder/Decoder.entitlements "$helper_offending" "$helper_allowed"
else
  check "$1" "$app_offending"
  check "$1/Contents/XPCServices/ScrunchDecoder.xpc" "$helper_offending" "$helper_allowed"
fi
exit $fail
