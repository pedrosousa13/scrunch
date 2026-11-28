#!/usr/bin/env bash
# Asserts the app runs in the App Sandbox with no network access.
# Usage: check-entitlements.sh [file.entitlements | Scrunch.app]
set -euo pipefail
cd "$(dirname "$0")/.."

target="${1:-app/Scrunch/Scrunch.entitlements}"
plist="$(mktemp)"
trap 'rm -f "$plist"' EXIT

if [[ -d "$target" ]]; then
  codesign -d --entitlements "$plist" --xml "$target" 2>/dev/null
else
  cp "$target" "$plist"
fi

value() { /usr/libexec/PlistBuddy -c "Print :$1" "$plist" 2>/dev/null; }

fail=0
if [[ "$(value com.apple.security.app-sandbox)" != "true" ]]; then
  echo "FAIL: $target: com.apple.security.app-sandbox is not true"
  fail=1
fi
for key in com.apple.security.network.client com.apple.security.network.server; do
  if value "$key" >/dev/null; then
    echo "FAIL: $target: $key must not be present"
    fail=1
  fi
done
[[ $fail -eq 0 ]] && echo "entitlements ok: $target"
exit $fail
