#!/usr/bin/env bash
# Builds, signs, notarizes and staples Scrunch.app and Scrunch-<version>.dmg, signs the DMG
# for Sparkle and writes the signed appcast, then leaves a draft GitHub release (the DMG and
# the appcast) and a Homebrew cask PR for the maintainer to publish and merge. Publishing the
# release deploys its appcast to https://scrunch.pedrosousa.me/appcast.xml
# (.github/workflows/appcast.yml).
#
# Usage: scripts/release.sh <version> [--local] [--allow-dirty]
#   <version>      must equal MARKETING_VERSION in app/project.yml, for example 0.1.0.
#   --local        stop after the verified DMG: no draft release, no cask PR.
#   --allow-dirty  build from a tree with uncommitted changes (for testing; never with a real
#                  release, as the draft release points at HEAD).
#
# Environment:
#   SCRUNCH_SIGN_IDENTITY  SHA-1 hash of the signing identity. Defaults to the first
#                          "Developer ID Application" identity in the keychain. A hash, not the
#                          name: the keychain can hold two certificates with the same name.
#
# Needs keychain access: codesign and notarytool use the login keychain, and notarytool uses
# the stored profile "scrunch-notary" (xcrun notarytool store-credentials scrunch-notary).
# Sparkle's sign_update uses the private EdDSA key in the login keychain under the account in
# sparkle_account below (shared with the maintainer's barista app); its public half must be
# SPARKLE_PUBLIC_ED_KEY in app/project.yml. Every Sparkle call goes through
# scripts/release/sparkle.sh, which is given that account. Key backup, loss and rotation:
# docs/security/sparkle-key.md.
# Everything is written under $SCRUNCH_BUILD_ROOT/release, outside the checkout (#195).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/build-dir.sh

repo=pedrosousa13/scrunch
tap=pedrosousa13/homebrew-tap
notary_profile=scrunch-notary
# The login keychain account that holds the Sparkle EdDSA key, named here only.
sparkle_account=barista

die() {
  echo "release.sh: $*" >&2
  exit 1
}
usage() {
  echo "Usage: scripts/release.sh <version> [--local] [--allow-dirty]" >&2
  exit 2
}
step() { echo "==> $*"; }
# shellcheck source=scripts/release/signing.sh
source scripts/release/signing.sh

version=""
local_only=0
allow_dirty=0
for arg in "$@"; do
  case "$arg" in
    --local) local_only=1 ;;
    --allow-dirty) allow_dirty=1 ;;
    -*) echo "release.sh: unknown option: $arg" >&2; usage ;;
    *)
      [[ -z "$version" ]] || { echo "release.sh: more than one version given" >&2; usage; }
      version="$arg"
      ;;
  esac
done
[[ -n "$version" ]] || usage
[[ $allow_dirty -eq 0 || $local_only -eq 1 ]] \
  || die "--allow-dirty only works with --local: a draft release must point at a committed tree"

# --- Preconditions: everything that can fail before the build, fails before the build. ---

[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "version must look like 1.2.3, got: $version"

marketing_version="$(sed -nE 's/^[[:space:]]*MARKETING_VERSION:[[:space:]]*"?([^"]*)"?[[:space:]]*$/\1/p' app/project.yml)"
[[ -n "$marketing_version" ]] || die "no MARKETING_VERSION in app/project.yml"
[[ "$version" == "$marketing_version" ]] \
  || die "version $version does not match MARKETING_VERSION $marketing_version in app/project.yml; bump it there and commit first"

command -v git >/dev/null || die "git is missing; it is needed to release"
tree_status="$(git status --porcelain)" || die "git status failed; run this from the scrunch checkout"
if [[ -n "$tree_status" ]]; then
  if [[ $allow_dirty -eq 1 ]]; then
    echo "release.sh: warning: building with uncommitted changes (--allow-dirty)" >&2
  else
    die "the tree has uncommitted changes; commit or stash them (or pass --allow-dirty to test)"
  fi
fi

tools=(xcodegen xcodebuild cargo cmake autoconf codesign xcrun hdiutil ditto spctl security shasum git
  file /usr/libexec/PlistBuddy /usr/bin/python3)
[[ $local_only -eq 1 ]] || tools+=(gh)
for tool in "${tools[@]}"; do
  command -v "$tool" >/dev/null || die "${tool##*/} is missing; it is needed to release"
done

# The public EdDSA key the app checks every update against (#4), checked before the keychain so
# a machine with no signing identity (CI) still refuses for this reason. Without it Sparkle installs
# nothing, so a release without it could never update.
public_ed_key="$(sed -nE 's/^[[:space:]]*SPARKLE_PUBLIC_ED_KEY:[[:space:]]*"?([^"]*)"?[[:space:]]*$/\1/p' app/project.yml)"
if [[ -z "$public_ed_key" ]]; then
  die "no Sparkle public key: SPARKLE_PUBLIC_ED_KEY in app/project.yml is empty. It is the public half of the key in the login keychain under account $sparkle_account; outside the Bash sandbox, print it with Sparkle's generate_keys --account $sparkle_account -p, put it back in SPARKLE_PUBLIC_ED_KEY and commit. Never run generate_keys without -p: that makes a new key. generate_keys is in DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin under the build root ($SCRUNCH_BUILD_ROOT) after any app build; see docs/security/sparkle-key.md."
fi
[[ "$public_ed_key" =~ ^[A-Za-z0-9+/]{43}=$ ]] \
  || die "SPARKLE_PUBLIC_ED_KEY $public_ed_key in app/project.yml is not an EdDSA public key (44 base64 characters, as generate_keys prints it)"

identity="${SCRUNCH_SIGN_IDENTITY:-}"
identities="$(security find-identity -v -p codesigning)" \
  || die "cannot read code signing identities from the keychain"
if [[ -z "$identity" ]]; then
  identity="$(awk '/"Developer ID Application: / { print $2; exit }' <<<"$identities")"
  [[ -n "$identity" ]] || die "no valid \"Developer ID Application\" identity in the keychain"
else
  grep -q " $identity \"Developer ID Application: " <<<"$identities" \
    || die "SCRUNCH_SIGN_IDENTITY $identity is not a valid Developer ID Application identity in the keychain"
fi

echo "Signing identity: $(grep -m1 " $identity " <<<"$identities" | sed -E 's/^ *[0-9]+\) //')"

xcrun notarytool history --keychain-profile "$notary_profile" >/dev/null 2>&1 \
  || die "notarytool cannot use keychain profile $notary_profile; store it with: xcrun notarytool store-credentials $notary_profile"

head="$(git rev-parse HEAD)"
tag="v$version"
branch="scrunch-$version"
if [[ $local_only -eq 0 ]]; then
  gh auth status >/dev/null 2>&1 || die "gh is not signed in; run: gh auth login"
  gh api "repos/$repo/commits/$head" >/dev/null 2>&1 \
    || die "HEAD $head is not on GitHub; push it first, as the draft release points at it"
  # Listed, not viewed by tag: a draft release has no tag yet, and must block too.
  releases="$(gh api --paginate "repos/$repo/releases" --jq '.[].tag_name')" \
    || die "cannot list the releases on $repo"
  if grep -qxF -- "$tag" <<<"$releases"; then
    die "a release $tag (maybe a draft) already exists on $repo; delete it with: gh release delete $tag -R $repo --yes"
  fi
  if gh api "repos/$repo/git/ref/tags/$tag" >/dev/null 2>&1; then
    die "tag $tag already exists on $repo"
  fi
  if gh api "repos/$tap/branches/$branch" >/dev/null 2>&1; then
    die "branch $branch already exists on $tap; close its PR and delete it first"
  fi
fi

# --- Build ---

build_root_mark
out="$SCRUNCH_BUILD_ROOT/release"
app="$out/Scrunch.app"
dmg="$out/Scrunch-$version.dmg"
rm -rf "$out"
mkdir -p "$out"

step "Engine"
scripts/build-engine.sh

step "Release build"
(cd app && xcodegen generate --quiet)
# Built ad hoc signed, as the project says; signed for real below, inside out.
xcodebuild -project app/Scrunch.xcodeproj -scheme Scrunch -configuration Release \
  -derivedDataPath "$out/DerivedData" -destination 'generic/platform=macOS' -quiet ARCHS=arm64 ONLY_ACTIVE_ARCH=NO build
ditto "$out/DerivedData/Build/Products/Release/Scrunch.app" "$app"

built_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
[[ "$built_version" == "$version" ]] || die "the built app says version $built_version, not $version"
built_bundle_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Contents/Info.plist")"
[[ "$built_bundle_version" == "$version" ]] \
  || die "the built app's CFBundleVersion is $built_bundle_version, not $version; Sparkle compares it to the appcast"
built_key="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$app/Contents/Info.plist")"
[[ "$built_key" == "$public_ed_key" ]] || die "the built app's SUPublicEDKey is $built_key, not $public_ed_key"

# Sparkle's tools, from the package xcodebuild resolved (the revision pinned in app/project.yml).
sparkle_bin="$out/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin"
for tool in sign_update generate_keys; do
  [[ -x "$sparkle_bin/$tool" ]] || die "Sparkle's $tool is missing from $sparkle_bin"
done
scripts/release/sparkle.sh "$sparkle_bin" "$sparkle_account" check-key "$public_ed_key"

# --- Sign ---

step "Sign Scrunch.app with Developer ID, inside out"
sign() {
  codesign --force --timestamp --options runtime --sign "$identity" "$@" \
    || die "codesign failed on ${*: -1}"
}
# The app's Mach lookup names hold $(PRODUCT_BUNDLE_IDENTIFIER), and its and the broker's
# application group $(SCRUNCH_APP_GROUP) (#141), which only Xcode's own signing expands; codesign
# would sign them as written (#25). Sign with the built app's bundle id and group in their place.
bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")" \
  || die "the built app has no CFBundleIdentifier"
app_group="$(/usr/libexec/PlistBuddy -c 'Print :ScrunchAppGroup' "$app/Contents/Info.plist")" \
  || die "the built app has no ScrunchAppGroup"
app_entitlements="$out/Scrunch.entitlements"
expand_entitlements app/Scrunch/Scrunch.entitlements "$bundle_id" "$app_group" "$app_entitlements" \
  || die "cannot expand the app's entitlements for $bundle_id"
broker_entitlements="$out/Broker.entitlements"
expand_entitlements app/Broker/Broker.entitlements "$bundle_id" "$app_group" "$broker_entitlements" \
  || die "cannot expand the broker's entitlements for $app_group"
# signed_code lists the app last, after everything nested in it. Saved once, so a failure to
# list stops the release and both loops below read the same list.
signed_list="$out/signed-code"
signed_code "$app" >"$signed_list" || die "cannot list the code to sign in $app"
while IFS= read -r -d '' path; do
  case "$path" in
    "$app")
      sign --entitlements "$app_entitlements" "$path" ;;
    */ScrunchDecoder.xpc)
      sign --entitlements app/Decoder/Decoder.entitlements "$path" ;;
    # The scrunch command's broker (#141): the App Sandbox and the application group. The
    # command itself gets none, below.
    */Contents/Helpers/ScrunchBroker)
      sign --entitlements "$broker_entitlements" "$path" ;;
    # Sparkle's downloader: the App Sandbox and the network client, the only network
    # entitlement in the app (#4). Sparkle's other services and tools get none.
    */Sparkle.framework/Versions/B/XPCServices/Downloader.xpc)
      sign --entitlements app/Sparkle/Downloader.entitlements "$path" ;;
    *)
      sign "$path" ;;
  esac
done <"$signed_list"

step "Check the signature"
codesign --verify --deep --strict --verbose=2 "$app"
# Every piece signed above, from the same list: Developer ID, a secure timestamp and the
# hardened runtime (#25).
while IFS= read -r -d '' code; do
  problems="$(signature_problems "$code")" || die "$problems"
done <"$signed_list"
scripts/check-entitlements.sh --release "$app"
scripts/check-engine-isolation.sh "$app"

# --- Notarize ---

# notarize <file>: submits it, waits, and fails with Apple's log unless it is accepted.
notarize() {
  local file="$1" result submitted=0 id status
  result="$(xcrun notarytool submit "$file" --keychain-profile "$notary_profile" \
    --wait --timeout 1h --output-format json)" && submitted=1
  { read -r id; read -r status; } < <(/usr/bin/python3 -I -c '
import json, sys
try:
    result = json.load(sys.stdin)
    id, status = str(result.get("id", "")), str(result.get("status", ""))
except Exception:
    id, status = "", ""
print(id)
print(status)
' <<<"$result")
  echo "notarization ${id:-(no id)}: ${status:-(no status)}"
  if [[ $submitted -eq 0 || "$status" != Accepted ]]; then
    echo "notarytool output:" >&2
    echo "${result:-(none)}" >&2
    if [[ -n "$id" ]]; then
      xcrun notarytool log "$id" --keychain-profile "$notary_profile" >&2 \
        || echo "release.sh: could not fetch the notarization log for $id" >&2
    fi
    die "notarization of $file failed (status: ${status:-none})"
  fi
}

step "Notarize Scrunch.app"
ditto -c -k --keepParent "$app" "$out/Scrunch.zip"
notarize "$out/Scrunch.zip"
rm "$out/Scrunch.zip"
xcrun stapler staple "$app"

step "Verify Scrunch.app"
xcrun stapler validate "$app"
spctl -a -vv -t exec "$app"

# --- DMG ---

step "Build $(basename "$dmg")"
staging="$out/dmg"
mkdir -p "$staging"
ditto "$app" "$staging/Scrunch.app"
ln -s /Applications "$staging/Applications"
hdiutil create -volname Scrunch -srcfolder "$staging" -fs HFS+ -format UDZO -ov "$dmg" >/dev/null
rm -rf "$staging"
codesign --force --timestamp --sign "$identity" "$dmg" || die "codesign failed on $dmg"

step "Notarize $(basename "$dmg")"
notarize "$dmg"
xcrun stapler staple "$dmg"

step "Verify $(basename "$dmg")"
xcrun stapler validate "$dmg"
spctl -a -vv -t open --context context:primary-signature "$dmg"

sha256="$(shasum -a 256 "$dmg" | awk '{ print $1 }')"
scripts/release/render-cask.sh "$version" "$sha256" >"$out/scrunch.rb"

# --- Sparkle: sign the final DMG and the appcast (#4) ---

step "Sign $(basename "$dmg") and the appcast for Sparkle"
ed_signature="$(scripts/release/sparkle.sh "$sparkle_bin" "$sparkle_account" sign-update "$dmg")"
length="$(stat -f %z "$dmg")"
scripts/release/render-appcast.sh "$version" "$ed_signature" "$length" \
  "$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')" >"$out/appcast.xml"
scripts/release/sparkle.sh "$sparkle_bin" "$sparkle_account" sign-appcast "$out/appcast.xml"

# --- Ghostscript's source (#134): AGPL, and not on crates.io, so each release carries it. ---

step "Archive the Ghostscript source"
ghostpdl=engine/third_party/ghostpdl
[[ "$(git submodule status "$ghostpdl")" == " "* ]] \
  || die "$ghostpdl is not checked out at its pinned commit; run: git submodule update --init --depth 1"
ghostpdl_commit="$(git -C "$ghostpdl" rev-parse HEAD)"
ghostscript_source="$out/ghostpdl-${ghostpdl_commit:0:12}-source.tar.gz"
git -C "$ghostpdl" archive --format=tar.gz --prefix="ghostpdl-$ghostpdl_commit/" -o "$ghostscript_source" HEAD

echo "$dmg"
echo "sha256 $sha256"
echo "Ghostscript source: $ghostscript_source"
echo "cask: $out/scrunch.rb"
echo "appcast: $out/appcast.xml"

if [[ $local_only -eq 1 ]]; then
  echo "Done (--local): no draft release, no cask PR, nothing to upload."
  exit 0
fi

# --- Publish drafts: the maintainer publishes the release and merges the cask PR. ---

step "Draft release $tag on $repo"
release_url="$(gh release create "$tag" "$dmg" "$out/appcast.xml" "$ghostscript_source" -R "$repo" --draft --target "$head" \
  --title "Scrunch $version" \
  --notes "Install with \`brew install --cask pedrosousa13/tap/scrunch\` or open $(basename "$dmg"). Needs macOS 26 on Apple silicon.

sha256: \`$sha256\`

$(basename "$ghostscript_source") is the source of Ghostscript (AGPL-3.0), commit $ghostpdl_commit, which Scrunch is built with to shrink PDFs.")" || die "gh release create failed"

step "Cask PR on $tap"
# The draft release exists from here on: say how to finish or undo it if the PR fails.
pushed=0
tap_failed() {
  echo "release.sh: $1" >&2
  echo "The draft release $tag exists on $repo, but the cask PR on $tap does not. Either:" >&2
  if [[ $pushed -eq 1 ]]; then
    cat >&2 <<EOF
  - open the PR by hand from the pushed branch $branch on $tap (title "scrunch $version"), or
  - delete the branch and the draft, then run this again:
      gh api -X DELETE repos/$tap/git/refs/heads/$branch
      gh release delete $tag -R $repo --yes
EOF
  else
    cat >&2 <<EOF
  - open the PR by hand with the rendered cask $out/scrunch.rb as Casks/scrunch.rb
    (branch $branch, title "scrunch $version"), or
  - delete the draft and run this again: gh release delete $tag -R $repo --yes
EOF
  fi
  exit 1
}
tap_dir="$(mktemp -d)"
trap 'rm -rf "$tap_dir"' EXIT
git clone --quiet --depth 1 "https://github.com/$tap.git" "$tap_dir/tap" \
  || tap_failed "cannot clone $tap"
git -C "$tap_dir/tap" switch --quiet -c "$branch" || tap_failed "cannot create branch $branch"
mkdir -p "$tap_dir/tap/Casks" || tap_failed "cannot create Casks in the tap clone"
cp "$out/scrunch.rb" "$tap_dir/tap/Casks/scrunch.rb" || tap_failed "cannot copy the cask"
git -C "$tap_dir/tap" add Casks/scrunch.rb || tap_failed "cannot stage the cask"
git -C "$tap_dir/tap" commit --quiet -m "scrunch $version" || tap_failed "cannot commit the cask"
git -C "$tap_dir/tap" -c credential.helper= -c 'credential.helper=!gh auth git-credential' \
  push --quiet origin "$branch" || tap_failed "cannot push $branch to $tap"
pushed=1
pr_url="$(cd "$tap_dir/tap" && gh pr create -R "$tap" --base main --head "$branch" \
  --title "scrunch $version" \
  --body "Cask for Scrunch $version. Merge after publishing the draft release: $release_url")" \
  || tap_failed "gh pr create failed (the branch $branch is pushed)"

echo
echo "Draft release: $release_url"
echo "Cask PR:       $pr_url"
echo "Publish the draft release first, then merge the cask PR. Publishing the release"
echo "deploys its appcast.xml to Cloudflare Pages (.github/workflows/appcast.yml)."
