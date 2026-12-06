#!/usr/bin/env bash
# Asserts the app runs in the App Sandbox with no network access, and that the decoder helper,
# which parses untrusted image bytes, has the App Sandbox and no other entitlement at all.
# The one network entitlement allowed is the network client on Sparkle's downloader XPC
# service, which downloads updates in its own sandbox (#4); no other code in the app may have
# a network entitlement.
# The app's entitlements must be exactly this allowlist (#25): the App Sandbox, user-selected
# read-write file access, so a file dropped on the menu bar icon can be shrunk in place (#103;
# it also covers the open panel's read, #8), app-scoped bookmarks, so a backup can restore the
# user file it came from (#105) and the output folder (#109) and the watched folders (#108) are
# kept across launches, and the two Mach lookup exceptions <bundle id>-spks and -spki
# that let the sandboxed app reach Sparkle's installer (ADR-0001, amendment 2026-12-01).
# <bundle id> is the app's CFBundleIdentifier, or the literal $(PRODUCT_BUNDLE_IDENTIFIER) in
# the source tree. Debug builds also carry get-task-allow, so it is allowed on the app except
# in signed mode. No code in the app may have a com.apple.security.cs.* key: each one turns
# off part of the hardened runtime, and nothing in the app needs one.
# Usage: check-entitlements.sh [--release] [Scrunch.app]
#   With no app, checks the entitlements files in the source tree.
#   With an app, checks the signed app, the helper and every other bundle or Mach-O in it.
#   --release: signed mode, for a Developer ID release build. Also fails on get-task-allow in
#              any bundle or Mach-O, the app included.
# scripts/test-check-entitlements.sh tests it.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=scripts/release/signing.sh
source scripts/release/signing.sh

release=0
args=()
for arg in "$@"; do
  case "$arg" in
    --release) release=1 ;;
    -*) echo "check-entitlements.sh: unknown option: $arg" >&2; exit 2 ;;
    *) args+=("$arg") ;;
  esac
done
[[ ${#args[@]} -le 1 ]] || { echo "Usage: check-entitlements.sh [--release] [Scrunch.app]" >&2; exit 2; }

fail=0
plist="$(mktemp)"
list="$(mktemp)"
trap 'rm -f "$plist" "$list"' EXIT

# Prints the entitlement keys of an .entitlements file or a signed bundle, one per line; then
# "true=<key>" for each key whose value is true, and "mach-lookup=<name>" for each Mach lookup
# name. Keys hold no "=", so the extra lines cannot pass for keys. Fails when there is nothing
# to read. Signed code with no entitlements prints nothing.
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
for key, value in entitlements.items():
    if value is True:
        print("true=" + key)
names = entitlements.get(sys.argv[2])
for name in names if isinstance(names, list) else []:
    print("mach-lookup=" + str(name))
' "$plist" "$mach"
}

# check <target> <offending key regex> [allowed key...]: the App Sandbox must be on, and no key
# but the allowed ones may match the offending regex.
check() {
  local target="$1" offending="$2" all ok=1 allowed=(-e "$sandbox") key
  shift 2
  for key in "$@"; do allowed+=(-e "$key"); done
  if ! all="$(keys "$target" 2>/dev/null)"; then
    echo "FAIL: $target: missing, unsigned or unreadable entitlements"
    fail=1
    return
  fi
  if ! grep -qxF "true=$sandbox" <<<"$all"; then
    echo "FAIL: $target: com.apple.security.app-sandbox is not true"
    ok=0
  fi
  while read -r key; do
    if [[ -n "$key" ]]; then
      echo "FAIL: $target: $key must not be present"
      ok=0
    fi
  done < <(grep -v = <<<"$all" | grep -v -x -F "${allowed[@]}" | grep -E "$offending" || true)
  if [[ $ok -eq 1 ]]; then
    echo "entitlements ok: $target"
  else
    fail=1
  fi
}

# app_check <target> <bundle id>: the app's entitlements must be exactly the allowlist.
app_check() {
  local target="$1" id="$2" all ok=1 key name allowed=("$sandbox" "$user_selected" "$bookmarks" "$mach")
  [[ $release -eq 1 ]] || allowed+=("$get_task_allow")
  if ! all="$(keys "$target" 2>/dev/null)"; then
    echo "FAIL: $target: missing, unsigned or unreadable entitlements"
    fail=1
    return
  fi
  for key in "$sandbox" "$user_selected" "$bookmarks"; do
    if ! grep -qxF "$key" <<<"$all"; then
      echo "FAIL: $target: $key is missing"
      ok=0
    elif ! grep -qxF "true=$key" <<<"$all"; then
      echo "FAIL: $target: $key is not true"
      ok=0
    fi
  done
  while read -r key; do
    if [[ -n "$key" ]]; then
      echo "FAIL: $target: $key must not be present"
      ok=0
    fi
  done < <(grep -v = <<<"$all" | grep -v -x -F "${allowed[@]/#/-e}" || true)
  if ! grep -qxF "$mach" <<<"$all"; then
    echo "FAIL: $target: $mach is missing"
    ok=0
  else
    while read -r name; do
      if [[ -n "$name" && "$name" != "$id-spks" && "$name" != "$id-spki" ]]; then
        echo "FAIL: $target: $mach: $name must not be present"
        ok=0
      fi
    done < <(sed -n 's/^mach-lookup=//p' <<<"$all")
    while read -r name; do
      if [[ -n "$name" ]]; then
        echo "FAIL: $target: $mach: $name is listed more than once"
        ok=0
      fi
    done < <(sed -n 's/^mach-lookup=//p' <<<"$all" | sort | uniq -d)
    for name in "$id-spks" "$id-spki"; do
      if ! grep -qxF "mach-lookup=$name" <<<"$all"; then
        echo "FAIL: $target: $mach: $name is missing"
        ok=0
      fi
    done
  fi
  if [[ $ok -eq 1 ]]; then
    echo "entitlements ok: $target"
  else
    fail=1
  fi
}

# forbidden <target>: unlike check, the App Sandbox is not required: Sparkle's installer and
# updater run outside it to replace the app. No key may match $forbidden.
forbidden() {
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
  done < <(grep -v = <<<"$all" | grep -E "$forbidden" || true)
  [[ $ok -eq 1 ]] || fail=1
}

sandbox=com.apple.security.app-sandbox
user_selected=com.apple.security.files.user-selected.read-write
bookmarks=com.apple.security.files.bookmarks.app-scope
mach=com.apple.security.temporary-exception.mach-lookup.global-name
get_task_allow=com.apple.security.get-task-allow
# Keys no bundle or executable but the app's own allowlist may have.
forbidden='^com\.apple\.security\.network\.|^com\.apple\.security\.cs\.'
[[ $release -eq 0 ]] || forbidden+='|^com\.apple\.security\.get-task-allow$'
# The helper: an allowlist of one. Any key but the App Sandbox is offending.
helper_offending='^.'
# Sparkle's downloader: an allowlist of two, the App Sandbox and the network client.
downloader_allowed=("$sandbox" com.apple.security.network.client)

if [[ ${#args[@]} -eq 0 ]]; then
  # shellcheck disable=SC2016 # the literal placeholder, as written in the source file
  app_check app/Scrunch/Scrunch.entitlements '$(PRODUCT_BUNDLE_IDENTIFIER)'
  check app/Decoder/Decoder.entitlements "$helper_offending" "$sandbox"
  check app/Sparkle/Downloader.entitlements "$helper_offending" "${downloader_allowed[@]}"
else
  app="${args[0]}"
  downloader="$app/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Downloader.xpc"
  if id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null)"; then
    app_check "$app" "$id"
  else
    echo "FAIL: $app: no CFBundleIdentifier in Contents/Info.plist"
    fail=1
  fi
  check "$app/Contents/XPCServices/ScrunchDecoder.xpc" "$helper_offending" "$sandbox"
  if [[ -d "$downloader" ]]; then
    check "$downloader" "$helper_offending" "${downloader_allowed[@]}"
  else
    echo "FAIL: $downloader: missing; Sparkle must download updates in its downloader service"
    fail=1
  fi
  # Every other bundle and every Mach-O that release.sh signs (signed_code: frameworks, dylibs,
  # Sparkle's Autoupdate): no network or cs.* key, and in signed mode no get-task-allow. A main
  # executable is checked with its bundle. The app, the helper and the downloader are checked
  # above.
  if ! signed_code "$app" >"$list"; then
    echo "FAIL: $app: cannot list the code in it"
    fail=1
  fi
  while IFS= read -r -d '' path; do
    case "$path" in
      "$app" | "$downloader" | "$downloader"/* | "$app/Contents/XPCServices/ScrunchDecoder.xpc") continue ;;
    esac
    forbidden "$path"
  done <"$list"
fi
exit $fail
