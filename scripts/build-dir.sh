# Sourced by the scripts that build (#195). Puts this checkout's build output outside it, in a
# folder Microsoft Defender does not scan:
#   SCRUNCH_BUILD_ROOT  ${SCRUNCH_BUILD_BASE:-~/Library/Developer/Xcode/DerivedData}/scrunch-<id>,
#                       where <id> is the checkout's folder name and a short hash of its path,
#                       so it stays the same for one checkout and differs between two. Set it to
#                       use another folder (CI points it back inside the checkout). A relative
#                       path is taken from the checkout's root, not from the current directory.
#   CARGO_TARGET_DIR    $SCRUNCH_BUILD_ROOT/target
# Xcode's DerivedData, the test result bundles and the release go under the root too.
# build_root_mark creates the root and records the checkout's path in it (.checkout), so
# scripts/clean-build.sh --merged can tell which checkout a root belongs to.

_scrunch_checkout="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
_scrunch_build_base="${SCRUNCH_BUILD_BASE:-$HOME/Library/Developer/Xcode/DerivedData}"
if [[ -z "${SCRUNCH_BUILD_ROOT:-}" ]]; then
  SCRUNCH_BUILD_ROOT="$_scrunch_build_base"
  SCRUNCH_BUILD_ROOT+="/scrunch-$(basename "$_scrunch_checkout")"
  SCRUNCH_BUILD_ROOT+="-$(printf '%s' "$_scrunch_checkout" | shasum -a 256 | cut -c1-8)"
elif [[ "$SCRUNCH_BUILD_ROOT" != /* ]]; then
  SCRUNCH_BUILD_ROOT="$_scrunch_checkout/$SCRUNCH_BUILD_ROOT"
fi
export SCRUNCH_BUILD_ROOT
export CARGO_TARGET_DIR="$SCRUNCH_BUILD_ROOT/target"

build_root_mark() {
  mkdir -p "$SCRUNCH_BUILD_ROOT"
  printf '%s\n' "$_scrunch_checkout" >"$SCRUNCH_BUILD_ROOT/.checkout"
}
