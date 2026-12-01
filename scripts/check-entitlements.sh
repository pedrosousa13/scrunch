#!/usr/bin/env bash
# Asserts the app runs in the App Sandbox with no network access, and that the decoder helper,
# which parses untrusted image bytes, has the App Sandbox and no other entitlement at all.
# The one network entitlement allowed is the network client on Sparkle's downloader XPC
# service, which downloads updates in its own sandbox (#4); no other code in the app may have
# a network entitlement. The app's other keys are not checked here; they open no network:
# the user-selected read-only file access (#8), and the two Mach lookup exceptions
# me.pedrosousa.scrunch-spks and -spki that let the sandboxed app reach Sparkle's installer
# (ADR-0001, amendment 2026-12-01).
# Usage: check-entitlements.sh [Scrunch.app]
#   With no argument, checks the entitlements files in the source tree.
#   With an app, checks the signed app, the helper and every other bundle or executable in it.
# scripts/test-check-entitlements.sh tests it.
set -euo pipefail
cd "$(dirname "$0")/.."

fail=0
plist="$(mktemp)"
trap 'rm -f "$plist"' EXIT

# Prints the entitlement keys of an .entitlements file or a signed bundle, one per line, and
# "sandbox=true" when the App Sandbox is on. Fails when there is nothing to read. Signed code
# with no entitlements prints nothing.
keys() {
  rm -f "$plist"
  if [[ -d "$1" || "$(file -b "$1")" == *Mach-O* ]]; then
    codesign -d --entitlements "$plist" --xml "$1" 2>/dev/null || return 1
    [[ -s "$plist" ]] || return 0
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

# check <target> <offending key regex> [allowed key...]: the App Sandbox must be on, and no key
# but the allowed ones may match the offending regex.
check() {
  local target="$1" offending="$2" all ok=1 allowed=(-e "sandbox=true") key
  shift 2
  for key in "$@"; do allowed+=(-e "$key"); done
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
  done < <(grep -v -x -F "${allowed[@]}" <<<"$all" | grep -E "$offending" || true)
  if [[ $ok -eq 1 ]]; then
    echo "entitlements ok: $target"
  else
    fail=1
  fi
}

# no_network <target>: unlike check, the App Sandbox is not required: Sparkle's installer and
# updater run outside it to replace the app. No network key may be present.
no_network() {
  local target="$1" all ok=1 key
  if ! all="$(keys "$target" 2>/dev/null)"; then
    echo "FAIL: $target: unsigned or unreadable entitlements"
    fail=1
    return
  fi
  while read -r key; do
    if [[ -n "$key" ]]; then
      echo "FAIL: $target: $key must not be present"
      ok=0
    fi
  done < <(grep -E "$network" <<<"$all" || true)
  [[ $ok -eq 1 ]] || fail=1
}

network='^com\.apple\.security\.network\.'
sandbox='com.apple.security.app-sandbox'
# The app: no network access.
app_offending="$network"
# The helper: an allowlist of one. Any key but the App Sandbox is offending.
helper_offending='^.'
# Sparkle's downloader: an allowlist of two, the App Sandbox and the network client.
downloader_allowed=("$sandbox" com.apple.security.network.client)

if [[ $# -eq 0 ]]; then
  check app/Scrunch/Scrunch.entitlements "$app_offending"
  check app/Decoder/Decoder.entitlements "$helper_offending" "$sandbox"
  check app/Sparkle/Downloader.entitlements "$helper_offending" "${downloader_allowed[@]}"
else
  app="$1"
  downloader="$app/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Downloader.xpc"
  check "$app" "$app_offending"
  check "$app/Contents/XPCServices/ScrunchDecoder.xpc" "$helper_offending" "$sandbox"
  if [[ -d "$downloader" ]]; then
    check "$downloader" "$helper_offending" "${downloader_allowed[@]}"
  else
    echo "FAIL: $downloader: missing; Sparkle must download updates in its downloader service"
    fail=1
  fi
  # Every other bundle, and every executable outside a bundle's MacOS folder (Sparkle's
  # Autoupdate): no network key. The app, the helper and the downloader are checked above.
  while IFS= read -r -d '' path; do
    case "$path" in
      "$downloader" | "$downloader"/* | "$app/Contents/XPCServices/ScrunchDecoder.xpc") continue ;;
      */Contents/MacOS/*) continue ;;
    esac
    if [[ -d "$path" ]]; then
      no_network "$path"
    elif [[ -f "$path" && ! -L "$path" && "$(file -b "$path")" == *Mach-O*executable* ]]; then
      no_network "$path"
    fi
  done < <(find "$app/Contents" \( -name '*.app' -o -name '*.xpc' -o -name '*.appex' -o -type f \) -print0)
fi
exit $fail
