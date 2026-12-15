#!/usr/bin/env bash
# Tests scripts/check-entitlements.sh on small fake apps, signed ad hoc with the entitlements
# under test: a good app passes; each way to open the network outside Sparkle's downloader
# fails; any app entitlement off the allowlist fails; the app and the broker must have exactly
# the one application group (#141); the scrunch command's Info.plist must name the code signatures
# of the broker and the app (#263); and in signed (--release) mode, get-task-allow and any
# com.apple.security.cs.* key fail in every bundle. Needs no keychain and no network; it compiles
# a stand-in for the scrunch command, with an Info.plist in its binary, with clang.
# The entitlement lists in APP, DECODER and the others split into one argument per key.
# shellcheck disable=SC2086
set -euo pipefail
cd "$(dirname "$0")/.."

fail=0
pass() { echo "ok: $1"; }
flunk() { echo "FAIL: $1"; fail=1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# entitlements <file> <key>...: a plist with each key set to true. A key written key=false is
# set to false; key=a,b is set to the array of strings a and b.
entitlements() {
  local file="$1" key value name names
  shift
  {
    echo '<?xml version="1.0" encoding="UTF-8"?>'
    echo '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
    echo '<plist version="1.0"><dict>'
    for key in "$@"; do
      if [[ "$key" != *=* ]]; then
        echo "<key>$key</key><true/>"
      elif [[ "${key#*=}" == false ]]; then
        echo "<key>${key%%=*}</key><false/>"
      else
        value="${key#*=}"
        echo "<key>${key%%=*}</key><array>"
        IFS=, read -r -a names <<<"$value"
        for name in "${names[@]}"; do echo "<string>$name</string>"; done
        echo "</array>"
      fi
    done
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
user_selected=com.apple.security.files.user-selected.read-write
read_only=com.apple.security.files.user-selected.read-only
bookmarks=com.apple.security.files.bookmarks.app-scope
get_task_allow=com.apple.security.get-task-allow
library_validation=com.apple.security.cs.disable-library-validation
# The fake app's bundle id is test.Scrunch (see bundle), so its Sparkle installer names are
# test.Scrunch-spks and -spki.
mach=com.apple.security.temporary-exception.mach-lookup.global-name
spks=test.Scrunch-spks
spki=test.Scrunch-spki
# The application group of the scrunch command's broker (#141): <team id>.<bundle id>.
groups=com.apple.security.application-groups
group=ABCDE12345.test.Scrunch
good_app="$sandbox $user_selected $bookmarks $mach=$spks,$spki $groups=$group"

# helper <path> <executable> <key>...: a copy of the executable with no bundle, signed ad hoc
# with those keys.
helper() {
  local path="$1"
  cp "$2" "$path"
  shift 2
  if [[ $# -gt 0 ]]; then
    entitlements "$tmp/helper.entitlements" "$@"
    codesign --force --sign - --entitlements "$tmp/helper.entitlements" "$path" 2>/dev/null
  else
    codesign --force --sign - "$path" 2>/dev/null
  fi
}

# scrunch_command <name> <key>...: a stand-in for the scrunch command, $tmp/<name>/scrunch, with an
# Info.plist in its binary, as Xcode puts it there, that sets each key=value.
scrunch_command() {
  local dir="$tmp/$1" key
  shift
  mkdir -p "$dir"
  {
    echo '<?xml version="1.0" encoding="UTF-8"?>'
    echo '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
    echo '<plist version="1.0"><dict>'
    for key in "$@"; do echo "<key>${key%%=*}</key><string>${key#*=}</string>"; done
    echo '</dict></plist>'
  } >"$dir/Info.plist"
  echo 'int main(void) { return 0; }' >"$dir/main.c"
  clang -o "$dir/scrunch" "$dir/main.c" -Wl,-sectcreate,__TEXT,__info_plist,"$dir/Info.plist"
}
app_requirement='ScrunchAppRequirement=identifier "test.Scrunch"'
broker_requirement='ScrunchBrokerRequirement=identifier "test.ScrunchBroker"'
scrunch_command good "$app_requirement" "$broker_requirement"
scrunch_command no-app-requirement "$broker_requirement"
scrunch_command empty-broker-requirement "$app_requirement" ScrunchBrokerRequirement=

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
  # The broker and the scrunch command (#141): executables with no bundle, in Contents/Helpers.
  mkdir -p "$root/Contents/Helpers"
  helper "$root/Contents/Helpers/ScrunchBroker" /usr/bin/true ${BROKER-$sandbox $groups=$group}
  helper "$root/Contents/Helpers/scrunch" "$tmp/${COMMAND_INFO-good}/scrunch" ${COMMAND-}
  [[ -z "${NO_BROKER-}" ]] || rm "$root/Contents/Helpers/ScrunchBroker"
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
  if [[ -n "${FRAMEWORK-}" ]]; then
    entitlements "$tmp/Sparkle.entitlements" $FRAMEWORK
    codesign --force --sign - --entitlements "$tmp/Sparkle.entitlements" "$framework" 2>/dev/null
  else
    codesign --force --sign - "$framework" 2>/dev/null
  fi
  # A loadable bundle, which no find for *.app, *.xpc or *.appex would see.
  bundle "$root/Contents/PlugIns/Extra.bundle" Extra ${BUNDLE-}
  bundle "$root" Scrunch ${APP-$good_app}
  echo "$root"
}

# passes <what> <app>; fails <what> <message regex> <app>. Options for the check, such as
# --release, go in CHECK_OPTIONS, set for one call.
passes() {
  local out
  if out="$(scripts/check-entitlements.sh ${CHECK_OPTIONS-} "$2" 2>&1)"; then pass "$1"; else flunk "$1: $out"; fi
}
fails() {
  local out
  if out="$(scripts/check-entitlements.sh ${CHECK_OPTIONS-} "$3" 2>&1)"; then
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
# The good app has app-scoped bookmarks, all that watched folders need (#108). Each other file
# access key a watched folder could seem to need fails below.

echo "--> Each way to open the network outside the downloader fails"
fails "network client on the app" "Scrunch.app: $client must not be present" \
  "$(APP="$sandbox $client" app app-client)"
fails "network server on the app" "Scrunch.app: $server must not be present" \
  "$(APP="$sandbox $server" app app-server)"
fails "app without the App Sandbox" "Scrunch.app: $sandbox is missing" \
  "$(APP="$user_selected $mach=$spks,$spki" app app-unsandboxed)"
fails "app with the App Sandbox set to false" "Scrunch.app: $sandbox is not true" \
  "$(APP="$sandbox=false $user_selected $mach=$spks,$spki" app app-sandbox-false)"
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

echo "--> The app's entitlements must be exactly the allowlist"
for key in "$library_validation" com.apple.security.cs.allow-dyld-environment-variables \
  com.apple.security.cs.allow-unsigned-executable-memory com.apple.security.files.downloads.read-write \
  com.apple.security.files.pictures.read-write \
  com.apple.security.temporary-exception.files.home-relative-path.read-write \
  com.apple.security.temporary-exception.files.absolute-path.read-only; do
  fails "app with $key" "Scrunch.app: $key must not be present" \
    "$(APP="$good_app $key" app "app-${key##*.}")"
done
fails "app with a third Mach lookup name" "Scrunch.app: $mach: test.Scrunch-other must not be present" \
  "$(APP="$sandbox $user_selected $mach=$spks,$spki,test.Scrunch-other" app mach-third)"
other_id_app="$(APP="$sandbox $user_selected $mach=other.app-spks,$spki" app mach-other)"
fails "app with a Mach lookup name listed twice" "Scrunch.app: $mach: $spks is listed more than once" \
  "$(APP="$sandbox $user_selected $mach=$spks,$spks,$spki" app mach-twice)"
fails "app with a Mach lookup name for another bundle id" \
  "Scrunch.app: $mach: other.app-spks must not be present" "$other_id_app"
fails "app with a Mach lookup name for another bundle id: the right name is missing" \
  "Scrunch.app: $mach: $spks is missing" "$other_id_app"
fails "app with no Mach lookup entry" "Scrunch.app: $mach is missing" \
  "$(APP="$sandbox $user_selected" app mach-missing)"
fails "app with user-selected read-write access set to false" "Scrunch.app: $user_selected is not true" \
  "$(APP="$sandbox $user_selected=false $mach=$spks,$spki" app user-selected-false)"
fails "app without user-selected read-write access" "Scrunch.app: $user_selected is missing" \
  "$(APP="$sandbox $mach=$spks,$spki" app user-selected-missing)"
fails "app with user-selected read-only access in place of read-write (#103)" "Scrunch.app: $read_only must not be present" \
  "$(APP="$sandbox $read_only $bookmarks $mach=$spks,$spki" app user-selected-read-only)"
fails "app with user-selected read-only access as well as read-write" "Scrunch.app: $read_only must not be present" \
  "$(APP="$good_app $read_only" app user-selected-both)"
fails "app with app-scoped bookmarks set to false" "Scrunch.app: $bookmarks is not true" \
  "$(APP="$sandbox $user_selected $bookmarks=false $mach=$spks,$spki" app bookmarks-false)"
fails "app without app-scoped bookmarks" "Scrunch.app: $bookmarks is missing" \
  "$(APP="$sandbox $user_selected $mach=$spks,$spki" app bookmarks-missing)"
fails "app with document-scoped bookmarks" "Scrunch.app: com.apple.security.files.bookmarks.document-scope must not be present" \
  "$(APP="$good_app com.apple.security.files.bookmarks.document-scope" app bookmarks-document)"
fails "cs.* key on Sparkle's installer" "Installer.xpc: $library_validation must not be present" \
  "$(INSTALLER="$library_validation" app installer-cs)"

echo "--> The app and the broker have exactly the one application group (#141)"
no_group="$sandbox $user_selected $bookmarks $mach=$spks,$spki"
fails "app without an application group" "Scrunch.app: $groups is missing" "$(APP="$no_group" app group-missing)"
fails "app with another bundle id's group" "Scrunch.app: $groups must be exactly one group" \
  "$(APP="$no_group $groups=ABCDE12345.other.app" app group-other)"
fails "app with a group without a team id" "Scrunch.app: $groups must be exactly one group" \
  "$(APP="$no_group $groups=test.Scrunch" app group-no-team)"
fails "app with a second group" "Scrunch.app: $groups must be exactly one group" \
  "$(APP="$no_group $groups=$group,ABCDE12345.test.Scrunch.other" app group-second)"
fails "broker with the network client" "ScrunchBroker: $client must not be present" \
  "$(BROKER="$sandbox $groups=$group $client" app broker-client)"
fails "broker with user-selected file access" "ScrunchBroker: $user_selected must not be present" \
  "$(BROKER="$sandbox $groups=$group $user_selected" app broker-files)"
fails "broker without the App Sandbox" "ScrunchBroker: com.apple.security.app-sandbox is not true" \
  "$(BROKER="$groups=$group" app broker-unsandboxed)"
fails "broker with another group than the app's" "ScrunchBroker: $groups must be exactly one group" \
  "$(BROKER="$sandbox $groups=ABCDE12345.test.Scrunch.other" app broker-group-other)"
fails "broker without a group" "ScrunchBroker: $groups is missing" "$(BROKER="$sandbox" app broker-group-missing)"
fails "no broker" "ScrunchBroker: missing" "$(NO_BROKER=1 app no-broker)"
fails "scrunch command with the network client" "scrunch: $client must not be present" \
  "$(COMMAND="$client" app command-client)"

echo "--> The scrunch command's Info.plist names the broker's and the app's code signatures (#263)"
fails "scrunch command without the app's requirement" "scrunch: Info.plist has no ScrunchAppRequirement" \
  "$(COMMAND_INFO=no-app-requirement app command-no-app-requirement)"
fails "scrunch command with an empty broker requirement" "scrunch: Info.plist has no ScrunchBrokerRequirement" \
  "$(COMMAND_INFO=empty-broker-requirement app command-empty-broker-requirement)"

debug_app="$(APP="$good_app $get_task_allow" app debug)"
passes "app with get-task-allow (a Debug build), not in signed mode" "$debug_app"

echo "--> In signed mode, get-task-allow and cs.* keys fail in every bundle"
CHECK_OPTIONS=--release passes "good app in signed mode" "$(app release-good)"
CHECK_OPTIONS=--release fails "get-task-allow on the app" "Scrunch.app: $get_task_allow must not be present" \
  "$debug_app"
CHECK_OPTIONS=--release fails "cs.* key on the decoder helper" "ScrunchDecoder.xpc: $library_validation must not be present" \
  "$(DECODER="$sandbox $library_validation" app release-decoder-cs)"
CHECK_OPTIONS=--release fails "cs.* key on the downloader" "Downloader.xpc: $library_validation must not be present" \
  "$(DOWNLOADER="$sandbox $client $library_validation" app release-downloader-cs)"
CHECK_OPTIONS=--release fails "cs.* key on Sparkle's installer" "Installer.xpc: $library_validation must not be present" \
  "$(INSTALLER="$library_validation" app release-installer-cs)"
CHECK_OPTIONS=--release fails "cs.* key on Sparkle's Updater.app" "Updater.app: $library_validation must not be present" \
  "$(UPDATER="$library_validation" app release-updater-cs)"
CHECK_OPTIONS=--release fails "cs.* key on Sparkle's Autoupdate" "Autoupdate: $library_validation must not be present" \
  "$(AUTOUPDATE="$library_validation" app release-autoupdate-cs)"
CHECK_OPTIONS=--release fails "cs.* key on Sparkle.framework" "Sparkle.framework: $library_validation must not be present" \
  "$(FRAMEWORK="$library_validation" app release-framework-cs)"
CHECK_OPTIONS=--release fails "cs.* key on a loadable bundle" "Extra.bundle: $library_validation must not be present" \
  "$(BUNDLE="$library_validation" app release-bundle-cs)"
CHECK_OPTIONS=--release fails "get-task-allow on a loadable bundle" "Extra.bundle: $get_task_allow must not be present" \
  "$(BUNDLE="$get_task_allow" app release-bundle-gta)"
CHECK_OPTIONS=--release fails "get-task-allow on the scrunch command" "scrunch: $get_task_allow must not be present" \
  "$(COMMAND="$get_task_allow" app release-command-gta)"
CHECK_OPTIONS=--release fails "get-task-allow on Sparkle's Autoupdate" "Autoupdate: $get_task_allow must not be present" \
  "$(AUTOUPDATE="$get_task_allow" app release-autoupdate-gta)"

exit $fail
