#!/usr/bin/env bash
# Tests scripts/build-dir.sh, the helper that puts a checkout's build output outside it (#195):
# the root is the same every time for one checkout, different for two checkouts, honours
# SCRUNCH_BUILD_ROOT, and sets CARGO_TARGET_DIR under it; and the scripts give SwiftPM a scratch
# path under it. The checkouts are copies of the helper in a temporary folder, and
# SCRUNCH_BUILD_BASE points the roots there; nothing here builds.
set -euo pipefail
cd "$(dirname "$0")/.."

fail=0
pass() { echo "ok: $1"; }
flunk() { echo "FAIL: $1"; fail=1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
for checkout in one two; do
  mkdir -p "$tmp/$checkout/scripts"
  cp scripts/build-dir.sh "$tmp/$checkout/scripts/"
done

# root_of <checkout> [VAR=value...]: the root the helper gives in that checkout, from another
# directory, with only the given variables set (and HOME).
root_of() {
  local checkout="$1"
  shift
  (cd / && env -i HOME="$HOME" PATH="$PATH" "$@" \
    bash -c 'source "$1" && echo "$SCRUNCH_BUILD_ROOT"' _ "$tmp/$checkout/scripts/build-dir.sh")
}

one="$(root_of one SCRUNCH_BUILD_BASE="$tmp/base")"
if [[ "$one" == "$(root_of one SCRUNCH_BUILD_BASE="$tmp/base")" ]]; then
  pass "one checkout gets the same root every time"
else
  flunk "one checkout got two roots: $one and $(root_of one SCRUNCH_BUILD_BASE="$tmp/base")"
fi

two="$(root_of two SCRUNCH_BUILD_BASE="$tmp/base")"
if [[ -n "$one" && "$one" != "$two" ]]; then
  pass "two checkouts get different roots"
else
  flunk "two checkouts got the same root: '$one'"
fi

case "$one" in
  "$tmp/base/scrunch-one-"*) pass "the root is scrunch-<folder>-<hash> in the base folder" ;;
  *) flunk "the root $one is not scrunch-one-<hash> in $tmp/base" ;;
esac

default="$(root_of one)"
case "$default" in
  "$HOME/Library/Developer/Xcode/DerivedData/scrunch-one-"*)
    pass "by default, the base is Xcode's DerivedData folder" ;;
  *) flunk "the default root $default is not in ~/Library/Developer/Xcode/DerivedData" ;;
esac
# The default root must not be created here: it is outside the temporary folder.
if [[ -e "$default" ]]; then
  flunk "the helper created $default; it must create a root only when it writes its marker"
  rm -rf "$default"
fi

override="$(root_of one SCRUNCH_BUILD_ROOT="$tmp/ci/build" SCRUNCH_BUILD_BASE="$tmp/base")"
if [[ "$override" == "$tmp/ci/build" ]]; then
  pass "SCRUNCH_BUILD_ROOT replaces the computed root"
else
  flunk "SCRUNCH_BUILD_ROOT=$tmp/ci/build gave $override"
fi

# A relative SCRUNCH_BUILD_ROOT is taken from the checkout's root, so a script that changes
# directory first, such as fuzz.sh, gets the same root as the others.
relative="$(root_of one SCRUNCH_BUILD_ROOT=ci/build)"
if [[ "$relative" == "$(cd "$tmp/one" && pwd -P)/ci/build" ]]; then
  pass "a relative SCRUNCH_BUILD_ROOT is taken from the checkout's root"
else
  flunk "SCRUNCH_BUILD_ROOT=ci/build gave $relative, not $tmp/one/ci/build"
fi

cargo_dir="$(cd / && env -i HOME="$HOME" PATH="$PATH" CARGO_TARGET_DIR=/elsewhere \
  SCRUNCH_BUILD_BASE="$tmp/base" \
  bash -c 'source "$1" && echo "$CARGO_TARGET_DIR"' _ "$tmp/one/scripts/build-dir.sh")"
if [[ "$cargo_dir" == "$one/target" ]]; then
  pass "CARGO_TARGET_DIR is the root's target folder"
else
  flunk "CARGO_TARGET_DIR is $cargo_dir, not $one/target"
fi

# build_root_mark writes the checkout's path into the root, for clean-build.sh --merged.
(cd / && env -i HOME="$HOME" PATH="$PATH" SCRUNCH_BUILD_BASE="$tmp/base" \
  bash -c 'source "$1" && build_root_mark' _ "$tmp/one/scripts/build-dir.sh")
if [[ "$(cat "$one/.checkout" 2>/dev/null)" == "$(cd "$tmp/one" && pwd -P)" ]]; then
  pass "build_root_mark records the checkout in the root"
else
  flunk "$one/.checkout does not hold $tmp/one"
fi

# SwiftPM writes .build next to the package unless told otherwise, so every swift build and
# swift test that a script runs must pass --scratch-path under the build root. Lines that end
# in a backslash are joined first, so a command split over two lines counts as one.
swift_commands="$(for script in scripts/*.sh scripts/release/*.sh; do
  [[ "$script" == scripts/test-build-dir.sh ]] && continue
  awk -v f="$script" '/\\$/ { sub(/\\$/, ""); line = line $0; next }
    { line = line $0; print f ": " line; line = "" }' "$script"
done | grep -E 'swift (build|test)' || true)"
if [[ -z "$swift_commands" ]]; then
  flunk "found no swift build or swift test command in the scripts"
elif unscoped="$(grep -v -- '--scratch-path "$SCRUNCH_BUILD_ROOT/swiftpm"' <<<"$swift_commands")"
then
  flunk "these swift commands do not pass --scratch-path under the build root: $unscoped"
else
  pass "every swift build and swift test in the scripts passes --scratch-path under the root"
fi

exit "$fail"
