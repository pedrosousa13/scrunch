# Signing helpers for scripts/release.sh, sourced by it. They sign nothing themselves and need
# no keychain; scripts/release/test-release.sh tests them on throwaway bundles signed ad hoc.
# shellcheck shell=bash

# is_main_executable <file>: true when the file is the main executable of the bundle whose
# Contents/MacOS folder holds it. Such a file is signed with its bundle, not on its own.
is_main_executable() {
  local file="$1" contents bundle_exe
  [[ "$(basename "$(dirname "$file")")" == MacOS ]] || return 1
  contents="$(dirname "$(dirname "$file")")"
  bundle_exe="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$contents/Info.plist" 2>/dev/null)" \
    || return 1
  [[ "$bundle_exe" == "$(basename "$file")" ]]
}

# signed_code <app>: prints, NUL-separated, everything release.sh signs in the app: every
# nested bundle (*.xpc, *.app, *.appex, *.framework, *.bundle, *.plugin), every Mach-O file
# that is not a bundle's main executable (Sparkle's Autoupdate, a framework's binary, a dylib),
# then the app itself. find -depth lists a directory's contents before the directory, so nested
# code comes before the bundle that seals it. The signing loop and the signature check both read
# this list, so nothing can be signed and left unchecked. Fails if find or file fails, so a
# caller that saves the list before reading it never works from a short one.
signed_code() {
  local app="$1" path kind pipe
  find "$app/Contents" -depth -print0 | while IFS= read -r -d '' path; do
    case "$path" in
      *.xpc | *.app | *.appex | *.framework | *.bundle | *.plugin)
        if [[ -d "$path" && ! -L "$path" ]]; then printf '%s\0' "$path"; fi ;;
      *)
        if [[ -f "$path" && ! -L "$path" ]]; then
          kind="$(file -b "$path")" || exit 1
          if [[ "$kind" == *Mach-O* ]] && ! is_main_executable "$path"; then
            printf '%s\0' "$path"
          fi
        fi
        ;;
    esac
  done
  pipe=("${PIPESTATUS[@]}")
  [[ ${pipe[0]} -eq 0 && ${pipe[1]} -eq 0 ]] || return 1
  printf '%s\0' "$app"
}

# signature_details_problems <path> <codesign -dvv output>: prints one line per problem with
# the signature that output describes, and fails if there is any: no Developer ID Application
# authority, no secure timestamp, no hardened runtime.
signature_details_problems() {
  local path="$1" details="$2" status=0
  if ! grep -q "^Authority=Developer ID Application: " <<<"$details"; then
    echo "$path is not signed by a Developer ID Application certificate"
    status=1
  fi
  if ! grep -q "^Timestamp=" <<<"$details"; then
    echo "$path has no secure timestamp"
    status=1
  fi
  if ! grep -q "flags=.*runtime" <<<"$details"; then
    echo "$path lacks the hardened runtime"
    status=1
  fi
  return $status
}

# signature_problems <path>: signature_details_problems on the path's codesign -dvv output.
signature_problems() {
  local details
  # Read into a variable, not piped into grep -q, so an early exit cannot fail the pipe.
  if ! details="$(codesign -dvv "$1" 2>&1)"; then
    echo "$1: cannot read the signature: $details"
    return 1
  fi
  signature_details_problems "$1" "$details"
}

# expand_entitlements <source> <bundle id> <app group> <destination>: writes the source
# entitlements with every $(PRODUCT_BUNDLE_IDENTIFIER) replaced by the bundle id and every
# $(SCRUNCH_APP_GROUP) by the application group (#141). Xcode expands build settings in
# entitlements only when it signs; codesign signs them as written. Fails if any other $(...)
# placeholder is left.
expand_entitlements() {
  /usr/bin/python3 -I -c '
import plistlib, sys
source, bundle_id, app_group, destination = sys.argv[1:]
def expand(value):
    if isinstance(value, str):
        value = value.replace("$(PRODUCT_BUNDLE_IDENTIFIER)", bundle_id).replace("$(SCRUNCH_APP_GROUP)", app_group)
        if "$(" in value:
            sys.exit(f"expand_entitlements: unexpanded {value} in {source}")
        return value
    if isinstance(value, list):
        return [expand(item) for item in value]
    if isinstance(value, dict):
        return {key: expand(item) for key, item in value.items()}
    return value
with open(source, "rb") as f:
    entitlements = expand(plistlib.load(f))
with open(destination, "wb") as out:
    plistlib.dump(entitlements, out)
' "$1" "$2" "$3" "$4"
}
