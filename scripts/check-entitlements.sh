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
# kept across launches, the two Mach lookup exceptions <bundle id>-spks and -spki
# that let the sandboxed app reach Sparkle's installer (ADR-0001, amendment 2026-12-01), and the
# one application group <team id>.<bundle id> that lets it reach the broker of the scrunch command
# (#141, ADR-0001 amendment 2026-12-11).
# The broker, Contents/Helpers/ScrunchBroker, has the App Sandbox and the app's application group,
# and no other entitlement. The scrunch command beside it is checked as any other code below, and
# its Info.plist, in its binary, must name the code signatures it requires of the broker and the
# app (#263).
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
# "true=<key>" for each key whose value is true, "mach-lookup=<name>" for each Mach lookup
# name, and "app-group=<name>" for each application group. Keys hold no "=", so the extra lines
# cannot pass for keys. Fails when there is nothing to read. Signed code with no entitlements
# prints nothing.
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
names = entitlements.get(sys.argv[3])
for name in names if isinstance(names, list) else []:
    print("app-group=" + str(name))
' "$plist" "$mach" "$groups"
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

# groups_check <target> <keys output> <pattern>: the application groups must be exactly one,
# matching the extended regex <pattern>. Prints it on success.
groups_check() {
  local target="$1" all="$2" pattern="$3" names
  names="$(sed -n 's/^app-group=//p' <<<"$all")"
  if ! grep -qxF "$groups" <<<"$all"; then
    echo "FAIL: $target: $groups is missing" >&2
    return 1
  fi
  if [[ "$(grep -c . <<<"$names")" -ne 1 ]] || ! grep -qxE -- "$pattern" <<<"$names"; then
    echo "FAIL: $target: $groups must be exactly one group matching $pattern, not: ${names//$'\n'/, }" >&2
    return 1
  fi
  echo "$names"
}

# app_check <target> <bundle id> <group pattern>: the app's entitlements must be exactly the
# allowlist. Sets app_group to its application group.
app_check() {
  local target="$1" id="$2" pattern="$3" all ok=1 key name allowed=("$sandbox" "$user_selected" "$bookmarks" "$mach" "$groups")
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
  app_group="$(groups_check "$target" "$all" "$pattern" 2>&1)" || { echo "$app_group"; app_group=""; ok=0; }
  if [[ $ok -eq 1 ]]; then
    echo "entitlements ok: $target"
  else
    fail=1
  fi
}

# broker_check <target>: the broker has the App Sandbox and the app's application group, and no
# other key.
broker_check() {
  local target="$1" all ok=1 names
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
  done < <(grep -v = <<<"$all" | grep -v -x -F -e "$sandbox" -e "$groups" || true)
  names="$(sed -n 's/^app-group=//p' <<<"$all")"
  if ! grep -qxF "$groups" <<<"$all"; then
    echo "FAIL: $target: $groups is missing"
    ok=0
  elif [[ -z "$app_group" || "$names" != "$app_group" ]]; then
    echo "FAIL: $target: $groups must be exactly one group, the app's ${app_group:-(none)}, not: ${names//$'\n'/, }"
    ok=0
  fi
  if [[ $ok -eq 1 ]]; then
    echo "entitlements ok: $target"
  else
    fail=1
  fi
}

# command_check <target>: the scrunch command's Info.plist, in its binary, has a non-empty
# ScrunchAppRequirement and ScrunchBrokerRequirement. A universal binary has one Info.plist per
# architecture: the first is read.
command_check() {
  local target="$1" info key ok=1
  info="$(otool -X -v -s __TEXT __info_plist "$target" 2>/dev/null | sed '/<\/plist>/q' || true)"
  for key in ScrunchAppRequirement ScrunchBrokerRequirement; do
    if ! /usr/bin/python3 -I -c '
import plistlib, sys
value = plistlib.loads(sys.stdin.buffer.read()).get(sys.argv[1])
sys.exit(0 if isinstance(value, str) and value.strip() else 1)
' "$key" <<<"$info" 2>/dev/null; then
      echo "FAIL: $target: Info.plist has no $key"
      ok=0
    fi
  done
  if [[ $ok -eq 1 ]]; then
    echo "code signing requirements ok: $target"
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
groups=com.apple.security.application-groups
app_group=""
# Keys no bundle or executable but the app's own allowlist may have.
forbidden='^com\.apple\.security\.network\.|^com\.apple\.security\.cs\.'
[[ $release -eq 0 ]] || forbidden+='|^com\.apple\.security\.get-task-allow$'
# The helper: an allowlist of one. Any key but the App Sandbox is offending.
helper_offending='^.'
# Sparkle's downloader: an allowlist of two, the App Sandbox and the network client.
downloader_allowed=("$sandbox" com.apple.security.network.client)

if [[ ${#args[@]} -eq 0 ]]; then
  # shellcheck disable=SC2016 # the literal placeholders, as written in the source files
  app_check app/Scrunch/Scrunch.entitlements '$(PRODUCT_BUNDLE_IDENTIFIER)' '\$\(SCRUNCH_APP_GROUP\)'
  broker_check app/Broker/Broker.entitlements
  check app/Decoder/Decoder.entitlements "$helper_offending" "$sandbox"
  check app/Sparkle/Downloader.entitlements "$helper_offending" "${downloader_allowed[@]}"
else
  app="${args[0]}"
  downloader="$app/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Downloader.xpc"
  if id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null)"; then
    # On macOS an application group starts with the team ID.
    app_check "$app" "$id" "[A-Z0-9]{10}\\.${id//./\\.}"
  else
    echo "FAIL: $app: no CFBundleIdentifier in Contents/Info.plist"
    fail=1
  fi
  check "$app/Contents/XPCServices/ScrunchDecoder.xpc" "$helper_offending" "$sandbox"
  broker_check "$app/Contents/Helpers/ScrunchBroker"
  command_check "$app/Contents/Helpers/scrunch"
  if [[ -d "$downloader" ]]; then
    check "$downloader" "$helper_offending" "${downloader_allowed[@]}"
  else
    echo "FAIL: $downloader: missing; Sparkle must download updates in its downloader service"
    fail=1
  fi
  # Every other bundle and every Mach-O that release.sh signs (signed_code: frameworks, dylibs,
  # Sparkle's Autoupdate, the scrunch command): no network or cs.* key, and in signed mode no
  # get-task-allow. A main executable is checked with its bundle. The app, the helper, the broker
  # and the downloader are checked above.
  if ! signed_code "$app" >"$list"; then
    echo "FAIL: $app: cannot list the code in it"
    fail=1
  fi
  while IFS= read -r -d '' path; do
    case "$path" in
      "$app" | "$downloader" | "$downloader"/* | "$app/Contents/XPCServices/ScrunchDecoder.xpc" | \
        "$app/Contents/Helpers/ScrunchBroker") continue ;;
    esac
    forbidden "$path"
  done <"$list"
fi
exit $fail
