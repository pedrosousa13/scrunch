#!/usr/bin/env bash
# Tests scripts/check-entitlements.sh on small fake apps, signed ad hoc with the entitlements
# under test: a good app passes, and each way to open the network outside Sparkle's downloader
# fails. Needs no keychain, no network and no build.
# The entitlement lists in APP, DECODER and the others split into one argument per key.
# shellcheck disable=SC2086
set -euo pipefail
cd "$(dirname "$0")/.."

fail=0
pass() { echo "ok: $1"; }
flunk() { echo "FAIL: $1"; fail=1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# entitlements <file> <key>...: a plist with each key set to true.
entitlements() {
  local file="$1" key
  shift
  {
    echo '<?xml version="1.0" encoding="UTF-8"?>'
    echo '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
    echo '<plist version="1.0"><dict>'
    for key in "$@"; do echo "<key>$key</key><true/>"; done
    echo '</dict></plist>'
  } >"$file"
}

# bundle <path> <executable> <key>...: a bundle with one executable, signed ad hoc with those
# entitlement keys. No keys: signed with no entitlements.
bundle() {
  local path="$1" name="$2"
  shift 2
  mkdir -p "$path/Contents/MacOS"
  cp /usr/bin/true "$path/Contents/MacOS/$name"
  cat >"$path/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>$name</string>
<key>CFBundleIdentifier</key><string>test.$name</string>
</dict></plist>
EOF
  if [[ $# -gt 0 ]]; then
    entitlements "$tmp/$name.entitlements" "$@"
    codesign --force --sign - --entitlements "$tmp/$name.entitlements" "$path" 2>/dev/null
  else
    codesign --force --sign - "$path" 2>/dev/null
  fi
}

sandbox=com.apple.security.app-sandbox
client=com.apple.security.network.client
server=com.apple.security.network.server
user_selected=com.apple.security.files.user-selected.read-only

# app <name> [overrides]: a fake Scrunch.app laid out like the real one. Each part's keys can
# be changed through the variables below, set for one call.
app() {
  local root="$tmp/$1/Scrunch.app"
  local sparkle="$root/Contents/Frameworks/Sparkle.framework/Versions/B"
  bundle "$root/Contents/XPCServices/ScrunchDecoder.xpc" ScrunchDecoder ${DECODER-$sandbox}
  mkdir -p "$sparkle/XPCServices"
  bundle "$sparkle/XPCServices/Downloader.xpc" Downloader ${DOWNLOADER-$sandbox $client}
  bundle "$sparkle/XPCServices/Installer.xpc" Installer ${INSTALLER-}
  bundle "$sparkle/Updater.app" Updater ${UPDATER-}
  cp /usr/bin/true "$sparkle/Autoupdate"
  if [[ -n "${AUTOUPDATE-}" ]]; then
    entitlements "$tmp/Autoupdate.entitlements" $AUTOUPDATE
    codesign --force --sign - --entitlements "$tmp/Autoupdate.entitlements" "$sparkle/Autoupdate" 2>/dev/null
  else
    codesign --force --sign - "$sparkle/Autoupdate" 2>/dev/null
  fi
  [[ -z "${NO_DOWNLOADER-}" ]] || rm -rf "$sparkle/XPCServices/Downloader.xpc"
  # Enough of a framework for codesign to seal it, so the app around it can be signed.
  mkdir -p "$sparkle/Resources"
  cp /usr/bin/true "$sparkle/Sparkle"
  cat >"$sparkle/Resources/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Sparkle</string>
<key>CFBundleIdentifier</key><string>test.Sparkle</string>
<key>CFBundlePackageType</key><string>FMWK</string>
</dict></plist>
EOF
  local framework="$root/Contents/Frameworks/Sparkle.framework"
  ln -s B "$framework/Versions/Current"
  ln -s Versions/Current/Sparkle "$framework/Sparkle"
  ln -s Versions/Current/Resources "$framework/Resources"
  codesign --force --sign - "$framework" 2>/dev/null
  bundle "$root" Scrunch ${APP-$sandbox $user_selected}
  echo "$root"
}

# passes <what> <app>; fails <what> <message regex> <app>
passes() {
  local out
  if out="$(scripts/check-entitlements.sh "$2" 2>&1)"; then pass "$1"; else flunk "$1: $out"; fi
}
fails() {
  local out
  if out="$(scripts/check-entitlements.sh "$3" 2>&1)"; then
    flunk "$1: exited 0"
  elif ! grep -qE -- "$2" <<<"$out"; then
    flunk "$1: expected /$2/, got: $out"
  else
    pass "$1"
  fi
}

echo "--> The source tree's entitlements pass"
if out="$(scripts/check-entitlements.sh 2>&1)"; then pass "source tree"; else flunk "source tree: $out"; fi

echo "--> An app laid out like Scrunch.app passes"
passes "sandboxed app, network only in Sparkle's downloader" "$(app good)"

echo "--> Each way to open the network outside the downloader fails"
fails "network client on the app" "Scrunch.app: $client must not be present" \
  "$(APP="$sandbox $client" app app-client)"
fails "network server on the app" "Scrunch.app: $server must not be present" \
  "$(APP="$sandbox $server" app app-server)"
fails "app without the App Sandbox" "Scrunch.app: com.apple.security.app-sandbox is not true" \
  "$(APP="$user_selected" app app-unsandboxed)"
fails "network client on the decoder helper" "ScrunchDecoder.xpc: $client must not be present" \
  "$(DECODER="$sandbox $client" app decoder-client)"
fails "network client on Sparkle's installer" "Installer.xpc: $client must not be present" \
  "$(INSTALLER="$sandbox $client" app installer-client)"
fails "network client on Sparkle's Updater.app" "Updater.app: $client must not be present" \
  "$(UPDATER="$client" app updater-client)"
fails "network client on Sparkle's Autoupdate" "Autoupdate: $client must not be present" \
  "$(AUTOUPDATE="$client" app autoupdate-client)"
fails "network server on the downloader" "Downloader.xpc: $server must not be present" \
  "$(DOWNLOADER="$sandbox $client $server" app downloader-server)"
fails "downloader without the App Sandbox" "Downloader.xpc: com.apple.security.app-sandbox is not true" \
  "$(DOWNLOADER="$client" app downloader-unsandboxed)"
fails "no downloader" "Downloader.xpc: missing" "$(NO_DOWNLOADER=1 app no-downloader)"

exit $fail
