#!/usr/bin/env bash
# Tests the release script's pure parts: the cask and the appcast it renders, the appcast check
# the deploy workflow runs, the preconditions it checks before building, the draft release's
# assets, and its signing helpers (what gets signed, the signature check, the expanded
# entitlements) on throwaway bundles signed ad hoc. Needs no keychain, no network and no build.
set -euo pipefail
cd "$(dirname "$0")/../.."

fail=0
pass() { echo "ok: $1"; }
flunk() { echo "FAIL: $1"; fail=1; }

# refuses <what> <message regex> <command...>: the command exits non-zero and says why.
refuses() {
  local what="$1" message="$2" out
  shift 2
  if out="$("$@" 2>&1)"; then
    flunk "$what: exited 0"
  elif ! grep -qE -- "$message" <<<"$out"; then
    flunk "$what: expected /$message/, got: $out"
  else
    pass "$what"
  fi
}

echo "--> The cask matches the golden file"
golden=scripts/release/testdata/scrunch-1.2.3.rb
sha=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
scripts/release/render-cask.sh 1.2.3 "$sha" >"$tmp/scrunch.rb"
if diff -u "$golden" "$tmp/scrunch.rb"; then
  pass "cask matches $golden"
else
  flunk "cask differs from $golden"
fi
if command -v ruby >/dev/null; then
  if ruby -c "$tmp/scrunch.rb" >/dev/null; then pass "cask parses as Ruby"; else flunk "cask does not parse as Ruby"; fi
fi
# The scrunch command (#141): Homebrew links the binary inside the app onto the PATH, where the
# project puts it (app/project.yml: the ScrunchCommand target, copied into Contents/Helpers).
if grep -qxF '  binary "#{appdir}/Scrunch.app/Contents/Helpers/scrunch"' "$tmp/scrunch.rb"; then
  pass "the cask links the scrunch command inside the app"
else
  flunk "the cask has no binary stanza for Scrunch.app/Contents/Helpers/scrunch"
fi
if grep -q 'PRODUCT_NAME: scrunch' app/project.yml && grep -q 'subpath: Contents/Helpers' app/project.yml; then
  pass "the project puts the scrunch command where the cask links it"
else
  flunk "app/project.yml does not build scrunch into Contents/Helpers"
fi

echo "--> The appcast matches the golden file"
golden=scripts/release/testdata/appcast-1.2.3.xml
signature="$(printf 'S%.0s' {1..86})=="
scripts/release/render-appcast.sh 1.2.3 "$signature" 4567890 "Tue, 01 Dec 2026 12:00:00 +0000" >"$tmp/appcast.xml"
if diff -u "$golden" "$tmp/appcast.xml"; then
  pass "appcast matches $golden"
else
  flunk "appcast differs from $golden"
fi
if xmllint --noout "$tmp/appcast.xml" 2>/dev/null; then pass "appcast is well-formed XML"; else flunk "appcast is not well-formed XML"; fi
# The app sets SURequireFeedBundleIdentifier (#271): Sparkle 2.11 reads sparkle:bundleIdentifier
# from the channel's children only, and rejects a feed whose identifiers miss the app's.
sparkle_ns=http://www.andymatuschak.org/xml-namespaces/sparkle
bundle_id_xpath="string(/rss/channel/*[local-name()='bundleIdentifier' and namespace-uri()='$sparkle_ns'])"
bundle_id="$(xmllint --xpath "$bundle_id_xpath" "$tmp/appcast.xml" 2>/dev/null || true)"
if [[ "$bundle_id" == me.pedrosousa.scrunch ]]; then
  pass "the appcast's channel carries sparkle:bundleIdentifier me.pedrosousa.scrunch"
else
  flunk "the appcast's channel has no sparkle:bundleIdentifier me.pedrosousa.scrunch, got: $bundle_id"
fi
if grep -qE '^[[:space:]]+PRODUCT_BUNDLE_IDENTIFIER: me\.pedrosousa\.scrunch$' app/project.yml; then
  pass "the app's bundle identifier is the one the appcast names"
else
  flunk "app/project.yml no longer builds the app as me.pedrosousa.scrunch"
fi
for bad in "1.2.3 not-base64! 4567890" "1.2.3 $signature 12ab"; do
  # shellcheck disable=SC2086 # one argument per word
  if scripts/release/render-appcast.sh $bad "Tue, 01 Dec 2026 12:00:00 +0000" >/dev/null 2>&1; then
    flunk "render-appcast.sh took a bad signature or length: $bad"
  else
    pass "render-appcast.sh refuses: ${bad#1.2.3 }"
  fi
done

echo "--> The appcast check passes a signed feed and fails a bad one (scripts/release/check-appcast.sh)"
if scripts/release/check-appcast.sh "$golden" >/dev/null 2>&1; then
  pass "check-appcast.sh passes $golden"
else
  flunk "check-appcast.sh fails $golden"
fi
sed 's/ sparkle:edSignature="[^"]*"//' "$golden" >"$tmp/unsigned.xml"
refuses "check-appcast.sh on a feed without sparkle:edSignature" "no sparkle:edSignature" \
  scripts/release/check-appcast.sh "$tmp/unsigned.xml"
sed 's/ sparkle:edSignature="[^"]*"/ sparkle:edSignature=""/' "$golden" >"$tmp/empty-signature.xml"
refuses "check-appcast.sh on an empty sparkle:edSignature" "no sparkle:edSignature" \
  scripts/release/check-appcast.sh "$tmp/empty-signature.xml"
sed '/<\/channel>/d' "$golden" >"$tmp/malformed.xml"
refuses "check-appcast.sh on malformed XML" "not well-formed XML" \
  scripts/release/check-appcast.sh "$tmp/malformed.xml"
refuses "check-appcast.sh on a missing file" "no such file" \
  scripts/release/check-appcast.sh "$tmp/missing.xml"
refuses "check-appcast.sh without a file" "Usage" scripts/release/check-appcast.sh


# A throwaway git repo holding just what the release script reads before it builds, so a test
# can dirty the tree without touching this one.
fixture() {
  local repo="$tmp/repo-$RANDOM"
  mkdir -p "$repo/scripts/release" "$repo/app"
  cp scripts/release.sh scripts/build-dir.sh "$repo/scripts/"
  cp scripts/release/render-cask.sh scripts/release/render-appcast.sh scripts/release/sparkle.sh \
    scripts/release/signing.sh "$repo/scripts/release/"
  cp app/project.yml "$repo/app/"
  git -C "$repo" init -q
  git -C "$repo" add -A
  git -C "$repo" -c user.name=test -c user.email=test@example.com commit -q -m fixture
  echo "$repo"
}

echo "--> The release script refuses before building"
repo="$(fixture)"
refuses "no version" "Usage" "$repo/scripts/release.sh"
refuses "bad version format" "version must look like" "$repo/scripts/release.sh" v0.1
refuses "unknown flag" "unknown option" "$repo/scripts/release.sh" 0.1.0 --publish
sed -i '' 's/MARKETING_VERSION: .*/MARKETING_VERSION: "4.5.6"/' "$repo/app/project.yml"
git -C "$repo" -c user.name=test -c user.email=test@example.com commit -q -am "4.5.6"
refuses "version other than MARKETING_VERSION" "does not match MARKETING_VERSION 4.5.6" \
  "$repo/scripts/release.sh" 4.5.7 --local
echo dirt >"$repo/dirt"
refuses "dirty tree" "uncommitted changes" "$repo/scripts/release.sh" 4.5.6 --local
refuses "--allow-dirty when publishing" "--allow-dirty only works with --local" \
  "$repo/scripts/release.sh" 4.5.6 --allow-dirty

# A PATH holding every command on this one, from which a test hides one tool at a time. ln
# keeps the first command of each name, as PATH lookup would, and complains about the rest.
bin="$tmp/bin"
mkdir -p "$bin"
IFS=: read -ra dirs <<<"$PATH"
for dir in "${dirs[@]}"; do
  [[ -d "$dir" ]] && ln -s "$dir"/* "$bin"/ 2>/dev/null || true
done
# without <tool> <command...>: runs the command with that PATH, less the tool.
# shellcheck disable=SC2329 # called through refuses
without() {
  local tool="$1" link="" status=0
  shift
  # A tool that is not installed is already hidden: nothing to remove or put back.
  if [[ -L "$bin/$tool" ]]; then
    link="$(readlink "$bin/$tool")"
    rm "$bin/$tool"
  fi
  PATH="$bin" "$@" || status=$?
  [[ -z "$link" ]] || ln -s "$link" "$bin/$tool"
  return "$status"
}

# release.sh checks its tools in this order, gh last. Hiding one only proves its check when
# every tool checked before it is here; otherwise the test would pass on an earlier miss.
read -ra checked <<<"$(sed -n '/^tools=(/,/)/p' scripts/release.sh | tr -d '()' | sed 's/^tools=//' | tr '\n' ' ')"
checked+=(gh)
# missing_tool_test <tool> <release.sh args...>
missing_tool_test() {
  local tool="$1" each
  shift
  for each in "${checked[@]}"; do
    if ! command -v "$each" >/dev/null; then
      echo "skip: missing $tool (${each##*/} is not installed here)"
      return
    fi
    [[ "$each" != "$tool" ]] || break
  done
  refuses "missing $tool" "$tool is missing" without "$tool" "$repo/scripts/release.sh" "$@"
}

rm "$repo/dirt"
for tool in xcodegen cargo autoconf hdiutil file; do
  missing_tool_test "$tool" 4.5.6 --local
done
missing_tool_test gh 4.5.6

echo "--> The release script refuses without the Sparkle public key"
# Checked after the tools, so only where every tool is installed.
all_tools=1
for each in "${checked[@]}"; do command -v "$each" >/dev/null || all_tools=0; done
if [[ $all_tools -eq 0 ]]; then
  echo "skip: Sparkle public key (a release tool is not installed here)"
else
  # The empty-key refusal still guards against the key being removed from project.yml.
  sed -i '' 's/SPARKLE_PUBLIC_ED_KEY: .*/SPARKLE_PUBLIC_ED_KEY: ""/' "$repo/app/project.yml"
  git -C "$repo" -c user.name=test -c user.email=test@example.com commit -q -am "no key" --allow-empty
  refuses "empty Sparkle public key" "no Sparkle public key.*generate_keys --account barista -p" \
    "$repo/scripts/release.sh" 4.5.6 --local
  sed -i '' 's/SPARKLE_PUBLIC_ED_KEY: .*/SPARKLE_PUBLIC_ED_KEY: "REPLACE_ME"/' "$repo/app/project.yml"
  git -C "$repo" -c user.name=test -c user.email=test@example.com commit -q -am "bad key"
  refuses "malformed Sparkle public key" "SPARKLE_PUBLIC_ED_KEY .* is not an EdDSA public key" \
    "$repo/scripts/release.sh" 4.5.6 --local
fi

echo "--> The draft release carries the DMG, the signed appcast and the Ghostscript source"
# Publishing the draft starts .github/workflows/appcast.yml, which deploys the appcast it finds
# among the release's assets. The gh release create line must list the files before its flags.
# Ghostscript is AGPL and not on crates.io, so each release carries its source too (#134).
create="$(grep -E '^[^#]*\$\(gh release create ' scripts/release.sh || true)"
if [[ "$(grep -c . <<<"$create")" -ne 1 ]]; then
  flunk "release.sh does not call gh release create exactly once: $create"
elif [[ "$create" =~ gh\ release\ create\ \"\$tag\"\ \"\$dmg\"\ \"\$out/appcast.xml\"\ \"\$ghostscript_source\"\ -R ]]; then
  pass "gh release create uploads \$dmg, \$out/appcast.xml and \$ghostscript_source"
else
  flunk "gh release create does not upload \$dmg, \$out/appcast.xml and \$ghostscript_source: $create"
fi
if grep -qE '^[^#]*git -C "\$ghostpdl" archive .*-o "\$ghostscript_source" HEAD' scripts/release.sh; then
  pass "release.sh archives the pinned Ghostscript submodule"
else
  flunk "release.sh does not archive the Ghostscript submodule into \$ghostscript_source"
fi
# The closing message: every echo after the cask PR is opened.
closing="$(sed -n '/^echo "Cask PR:/,$p' scripts/release.sh)"
if [[ -z "$closing" ]]; then
  flunk "release.sh has no closing message"
elif grep -qiE 'upload|scrunch\.pedrosousa\.me' <<<"$closing"; then
  flunk "the closing message still asks for a manual appcast upload: $closing"
elif ! tr '\n' ' ' <<<"$closing" | grep -qiE 'publish.*deploy|deploy.*publish'; then
  flunk "the closing message does not say the appcast deploys on publish: $closing"
else
  pass "the closing message says publishing deploys the appcast and asks for no upload"
fi

echo "--> Every Sparkle key and signing call names the barista keychain account"
# Stub generate_keys and sign_update record their arguments, one call per line, so the test
# needs no keychain and no build. Every call release.sh makes through sparkle.sh must carry
# --account barista: a call without it would use the default account, which holds no key.
stub="$tmp/sparkle-bin"
mkdir -p "$stub"
stub_key="$(printf 'K%.0s' {1..43})="
cat >"$stub/generate_keys" <<STUB
#!/bin/bash
echo "generate_keys \$* " >>"$stub/calls"
echo "$stub_key"
STUB
cat >"$stub/sign_update" <<'STUB'
#!/bin/bash
echo "sign_update $* " >>"$(dirname "$0")/calls"
[[ " $* " != *" -p "* ]] || echo "sig=="
STUB
chmod +x "$stub/generate_keys" "$stub/sign_update"
echo stand-in >"$tmp/Scrunch-1.2.3.dmg"
# release.sh names the account once and hands it to sparkle.sh, which names none of its own.
account="$(sed -nE 's/^sparkle_account=([a-z]+)$/\1/p' scripts/release.sh)"
if [[ "$account" == barista ]]; then
  pass "release.sh names the Sparkle account once: sparkle_account=barista"
else
  flunk "release.sh does not set sparkle_account=barista"
fi
named="$(grep -vE '^[[:space:]]*#' scripts/release.sh scripts/release/sparkle.sh | grep -c barista || true)"
if [[ "$named" -eq 1 ]]; then
  pass "no other code line in release.sh or sparkle.sh names barista"
else
  flunk "barista is named in $named code lines of release.sh and sparkle.sh, not 1"
fi
if scripts/release/sparkle.sh "$stub" "$account" check-key "$stub_key" >/dev/null \
  && [[ "$(scripts/release/sparkle.sh "$stub" "$account" sign-update "$tmp/Scrunch-1.2.3.dmg")" == "sig==" ]] \
  && scripts/release/sparkle.sh "$stub" "$account" sign-appcast "$tmp/appcast.xml" >/dev/null; then
  pass "sparkle.sh checks the key and signs the DMG and the appcast"
else
  flunk "sparkle.sh failed with stub tools"
fi
# The key check, signing and verifying the DMG, signing and verifying the appcast.
calls=0
[[ ! -f "$stub/calls" ]] || calls="$(wc -l <"$stub/calls" | tr -d ' ')"
if [[ "$calls" -eq 5 ]]; then
  pass "sparkle.sh made 5 tool calls"
else
  flunk "sparkle.sh made ${calls:-0} tool calls, not 5"
fi
if [[ ! -s "$stub/calls" ]]; then
  flunk "no Sparkle call was recorded"
elif without_account="$(grep -v -- ' --account barista ' "$stub/calls")"; then
  flunk "a Sparkle call without --account barista: $without_account"
else
  pass "every Sparkle call carries --account barista"
fi
# The account is the one release.sh passes, not one sparkle.sh keeps.
rm -f "$stub/calls"
scripts/release/sparkle.sh "$stub" elsewhere sign-update "$tmp/Scrunch-1.2.3.dmg" >/dev/null || true
if [[ -s "$stub/calls" ]] && ! grep -qv -- ' --account elsewhere ' "$stub/calls"; then
  pass "sparkle.sh uses the account it is given"
else
  flunk "sparkle.sh did not use the account it was given: $(cat "$stub/calls" 2>/dev/null)"
fi
refuses "sparkle.sh without an account" "Usage" scripts/release/sparkle.sh "$stub" check-key "$stub_key"
refuses "sparkle.sh with an empty account" "Usage" scripts/release/sparkle.sh "$stub" "" check-key "$stub_key"
refuses "keychain key other than SPARKLE_PUBLIC_ED_KEY" "account barista.*is not SPARKLE_PUBLIC_ED_KEY" \
  scripts/release/sparkle.sh "$stub" barista check-key "$(printf 'L%.0s' {1..43})="
# A failed key read says what generate_keys said.
broken="$tmp/sparkle-bin-broken"
mkdir -p "$broken"
printf '#!/bin/bash\necho "stub: errSecInteractionNotAllowed" >&2\nexit 1\n' >"$broken/generate_keys"
chmod +x "$broken/generate_keys"
refuses "failed key read shows generate_keys's error" \
  "cannot read the Sparkle key.*account barista.*stub: errSecInteractionNotAllowed" \
  scripts/release/sparkle.sh "$broken" barista check-key "$stub_key"

# The stubs prove sparkle.sh; this proves release.sh calls Sparkle's tools only through it.
# direct_sparkle_calls <file>: prints each line that names a Sparkle tool or the bin folder,
# once comment lines, the tool-existence loop and the text of die and echo messages are left
# out. Anything left is a direct call.
direct_sparkle_calls() {
  grep -vE '^[[:space:]]*#' "$1" \
    | sed -E -e 's/(die|echo)[[:space:]]+"([^"\\]|\\.)*"//g' \
      -e 's/for tool in [a-z_ ]*;//' -e 's/-x "\$sparkle_bin\/\$tool"//' \
    | grep -nE 'sign_update|generate_keys|sparkle_bin\}?/' || true
}
direct_calls="$(direct_sparkle_calls scripts/release.sh)"
if [[ -n "$direct_calls" ]]; then
  flunk "release.sh calls a Sparkle tool directly, not through sparkle.sh: $direct_calls"
else
  pass "release.sh calls Sparkle's tools only through sparkle.sh"
fi
# The guard itself: a copy of release.sh with one direct call injected must be caught.
for injected in \
  '"$out/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update" "$dmg"' \
  '"$x/generate_keys" -p' \
  'key="$("$sparkle_bin/generate_keys" -p)" || die "no key"' \
  'die "message" ; "$x/sign_update" file' \
  '"${sparkle_bin}/$tool" --verify "$dmg"'; do
  cp scripts/release.sh "$tmp/release-injected.sh"
  printf '%s\n' "$injected" >>"$tmp/release-injected.sh"
  if [[ -n "$(direct_sparkle_calls "$tmp/release-injected.sh")" ]]; then
    pass "the direct-call guard catches: $injected"
  else
    flunk "the direct-call guard misses: $injected"
  fi
done

echo "--> One list of what gets signed, inside out (scripts/release/signing.sh)"
# shellcheck source=scripts/release/signing.sh
source scripts/release/signing.sh
# A throwaway app laid out like Scrunch.app: a helper, a framework holding an app, an XPC
# service and a standalone executable. Only signed_code reads it, so nothing is signed.
fake="$tmp/signed-code/Fake.app"
fw="$fake/Contents/Frameworks/Kit.framework"
mkdir -p "$fake/Contents/MacOS" "$fake/Contents/XPCServices/Helper.xpc/Contents/MacOS" \
  "$fw/Versions/B/XPCServices/Downloader.xpc/Contents/MacOS" "$fw/Versions/B/Updater.app/Contents/MacOS"
# info <contents folder> <executable>
info() {
  printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>CFBundleExecutable</key><string>%s</string></dict></plist>\n' "$2" >"$1/Info.plist"
  cp /usr/bin/true "$1/MacOS/$2"
}
info "$fake/Contents" Fake
info "$fake/Contents/XPCServices/Helper.xpc/Contents" Helper
info "$fw/Versions/B/XPCServices/Downloader.xpc/Contents" Downloader
info "$fw/Versions/B/Updater.app/Contents" Updater
cp /usr/bin/true "$fw/Versions/B/Kit"
cp /usr/bin/true "$fw/Versions/B/Autoupdate"
echo "not code" >"$fw/Versions/B/notes.txt"
ln -s B "$fw/Versions/Current"
ln -s Versions/Current/Kit "$fw/Kit"
listed="$(signed_code "$fake" | tr '\0' '\n' | sed "s|^$tmp/signed-code/||")"
expected="Fake.app
Fake.app/Contents/Frameworks/Kit.framework
Fake.app/Contents/Frameworks/Kit.framework/Versions/B/Autoupdate
Fake.app/Contents/Frameworks/Kit.framework/Versions/B/Kit
Fake.app/Contents/Frameworks/Kit.framework/Versions/B/Updater.app
Fake.app/Contents/Frameworks/Kit.framework/Versions/B/XPCServices/Downloader.xpc
Fake.app/Contents/XPCServices/Helper.xpc"
if [[ "$(sort <<<"$listed")" == "$expected" ]]; then
  pass "signed_code lists every bundle and standalone Mach-O, not main executables, symlinks or data"
else
  flunk "signed_code listed: $listed"
fi
if [[ "$(tail -n1 <<<"$listed")" == Fake.app ]]; then pass "the app is signed last"; else flunk "the app is not last: $listed"; fi
if signed_code "$tmp/signed-code/Missing.app" >/dev/null 2>&1; then
  flunk "signed_code succeeds on an app that is not there"
else
  pass "signed_code fails when it cannot list the app's contents"
fi
inside_out=1
while IFS= read -r path; do
  # Nothing inside a path may come after it.
  # Fixed strings, not regexes: ENVIRON, unlike awk -v, takes the path as written.
  if P="$path" awk 'found && index($0, ENVIRON["P"] "/") == 1 { bad = 1 }
    $0 == ENVIRON["P"] { found = 1 } END { exit !bad }' <<<"$listed"; then inside_out=0; fi
done <<<"$listed"
if [[ $inside_out -eq 1 ]]; then pass "nested code comes before the bundle that seals it"; else flunk "not inside out: $listed"; fi
if grep -qF 'signed_code "$app" >"$signed_list" || die' scripts/release.sh \
  && [[ "$(grep -cxF 'done <"$signed_list"' scripts/release.sh)" -eq 2 ]] \
  && ! grep -qE '^[^#]*find .*\$app' scripts/release.sh; then
  pass "release.sh signs and checks the same list: both loops read one saved signed_code list, neither runs find"
else
  flunk "release.sh does not both sign and check what signed_code lists"
fi

echo "--> The signature check rejects code without the hardened runtime or a secure timestamp"
# Throwaway bundles signed ad hoc: no keychain, no Developer ID. An ad hoc signature never has a
# secure timestamp or a Developer ID authority, so the passing case adds those two lines to the
# real codesign output of a bundle signed with the hardened runtime.
sig="$tmp/signature"
mkdir -p "$sig/Plain.app/Contents/MacOS" "$sig/Runtime.app/Contents/MacOS"
info "$sig/Plain.app/Contents" Plain
info "$sig/Runtime.app/Contents" Runtime
cp /usr/bin/true "$sig/tool"
codesign --force --sign - "$sig/Plain.app" 2>/dev/null
codesign --force --sign - --options runtime "$sig/Runtime.app" 2>/dev/null
codesign --force --sign - "$sig/tool" 2>/dev/null
# problems <what> <must match> <must not match or ""> <path>
problems() {
  local out
  if out="$(signature_problems "$4")"; then
    flunk "$1: no problem found"
  elif ! grep -qE -- "$2" <<<"$out"; then
    flunk "$1: expected /$2/, got: $out"
  elif [[ -n "$3" ]] && grep -qE -- "$3" <<<"$out"; then
    flunk "$1: unexpected /$3/ in: $out"
  else
    pass "$1"
  fi
}
problems "bundle signed without --options runtime" "Plain.app lacks the hardened runtime" "" "$sig/Plain.app"
problems "standalone Mach-O signed without --options runtime" "tool lacks the hardened runtime" "" "$sig/tool"
problems "bundle signed with the runtime, without --timestamp" "Runtime.app has no secure timestamp" \
  "hardened runtime" "$sig/Runtime.app"
problems "ad hoc signature" "Runtime.app is not signed by a Developer ID Application certificate" "" "$sig/Runtime.app"
problems "unsigned code" "cannot read the signature" "" "$sig/Plain.app/Contents/Info.plist"
details="$(codesign -dvv "$sig/Runtime.app" 2>&1)
Authority=Developer ID Application: Test (ABCDE12345)
Timestamp=2 Dec 2026 at 12:00:00"
if out="$(signature_details_problems "$sig/Runtime.app" "$details")"; then
  pass "the runtime flag, a timestamp and a Developer ID authority pass"
else
  flunk "a good signature was rejected: $out"
fi

echo "--> The app is signed with its Mach lookup names expanded"
# codesign signs \$(PRODUCT_BUNDLE_IDENTIFIER) as written; only Xcode expands it.
mkdir -p "$sig/Expanded.app/Contents/MacOS"
info "$sig/Expanded.app/Contents" Expanded
expand_entitlements app/Scrunch/Scrunch.entitlements me.example.app ABCDE12345.me.example.app "$sig/expanded.entitlements"
codesign --force --sign - --entitlements "$sig/expanded.entitlements" "$sig/Expanded.app" 2>/dev/null
signed="$(codesign -d --entitlements - --xml "$sig/Expanded.app" 2>/dev/null | plutil -p - 2>/dev/null)"
if grep -q '"me.example.app-spks"' <<<"$signed" && grep -q '"me.example.app-spki"' <<<"$signed" \
  && grep -q '"ABCDE12345.me.example.app"' <<<"$signed" && ! grep -qF '$(' <<<"$signed"; then
  pass "the signed app carries me.example.app-spks and -spki, and its application group"
else
  flunk "the signed app's entitlements: $signed"
fi
printf '<plist version="1.0"><dict><key>k</key><string>$(OTHER)</string></dict></plist>\n' >"$sig/other.entitlements"
refuses "a placeholder other than PRODUCT_BUNDLE_IDENTIFIER" 'unexpanded \$\(OTHER\)' \
  expand_entitlements "$sig/other.entitlements" me.example.app ABCDE12345.me.example.app "$sig/other-out.entitlements"
if grep -q 'expand_entitlements app/Scrunch/Scrunch.entitlements' scripts/release.sh \
  && ! grep -qE 'sign .*--entitlements app/Scrunch/Scrunch.entitlements' scripts/release.sh; then
  pass "release.sh signs the app with the expanded entitlements"
else
  flunk "release.sh signs the app with the source entitlements and their placeholders"
fi
# The broker (#141) holds $(SCRUNCH_APP_GROUP) too.
if grep -q 'expand_entitlements app/Broker/Broker.entitlements' scripts/release.sh \
  && grep -qE '\*/Contents/Helpers/ScrunchBroker\)' scripts/release.sh \
  && ! grep -qE 'sign .*--entitlements app/Broker/Broker.entitlements' scripts/release.sh; then
  pass "release.sh signs the broker with its expanded entitlements"
else
  flunk "release.sh does not sign the broker with its expanded entitlements"
fi

exit $fail
