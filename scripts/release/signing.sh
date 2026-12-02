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
# that is not a bundle's main executable (Sparkle's Autoupdate, a framework's binary), then the
# app itself. find -depth lists a directory's contents before the directory, so nested code
# comes before the bundle that seals it. The signing loop and the signature check both read
# this list, so nothing can be signed and left unchecked.
signed_code() {
  local app="$1" path
  while IFS= read -r -d '' path; do
    case "$path" in
      *.xpc | *.app | *.appex | *.framework | *.bundle | *.plugin)
        [[ -d "$path" && ! -L "$path" ]] && printf '%s\0' "$path" ;;
      *)
        if [[ -f "$path" && ! -L "$path" ]] && [[ "$(file -b "$path")" == *Mach-O* ]] \
          && ! is_main_executable "$path"; then
          printf '%s\0' "$path"
        fi
        ;;
    esac
  done < <(find "$app/Contents" -depth -print0)
  printf '%s\0' "$app"
}

# signature_details_problems <path> <codesign -dvv output>: prints one line per problem with
# the signature that output describes, and fails if there is any: no Developer ID Application
# authority, no secure timestamp, no hardened runtime.
signature_details_problems() {
  local path="$1" details="$2" ok=0
  if ! grep -q "^Authority=Developer ID Application: " <<<"$details"; then
    echo "$path is not signed by a Developer ID Application certificate"
    ok=1
  fi
  if ! grep -q "^Timestamp=" <<<"$details"; then
    echo "$path has no secure timestamp"
    ok=1
  fi
  if ! grep -q "flags=.*runtime" <<<"$details"; then
    echo "$path lacks the hardened runtime"
    ok=1
  fi
  return $ok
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

# expand_entitlements <source> <bundle id> <destination>: writes the source entitlements with
# every $(PRODUCT_BUNDLE_IDENTIFIER) replaced by the bundle id. Xcode expands build settings in
# entitlements only when it signs; codesign signs them as written. Fails if any other $(...)
# placeholder is left.
expand_entitlements() {
  /usr/bin/python3 -I -c '
import plistlib, sys
source, bundle_id, destination = sys.argv[1:]
def expand(value):
    if isinstance(value, str):
        value = value.replace("$(PRODUCT_BUNDLE_IDENTIFIER)", bundle_id)
        if "$(" in value:
            sys.exit(f"expand_entitlements: unexpanded {value} in {source}")
        return value
    if isinstance(value, list):
        return [expand(item) for item in value]
    if isinstance(value, dict):
        return {key: expand(item) for key, item in value.items()}
    return value
entitlements = expand(plistlib.load(open(source, "rb")))
with open(destination, "wb") as out:
    plistlib.dump(entitlements, out)
' "$1" "$2" "$3"
}
