#!/usr/bin/env bash
# Deletes build output that scripts/build-dir.sh put outside the checkout (#195).
# Usage: scripts/clean-build.sh            deletes this checkout's build root.
#        scripts/clean-build.sh --merged   deletes the build roots, in the base folder, of
#                                          checkouts that no longer exist or whose branch is
#                                          merged: an ancestor of origin/main that was pushed,
#                                          or one whose upstream branch is gone.
# --merged keeps the root of a checkout on main, on a detached HEAD, or on a branch that was
# never pushed (one made from origin/main tracks main until then), and every folder with no
# .checkout marker, such as Xcode's own DerivedData.
# Branches are squash merged and deleted on GitHub: run git fetch --prune origin first, so a
# merged branch's upstream shows as gone.
set -euo pipefail
source "$(dirname "$0")/build-dir.sh"

# merged <checkout>: succeeds if the checkout's branch is merged, as described above.
merged() {
  local branch upstream
  branch="$(git -C "$1" symbolic-ref --short -q HEAD)" || return 1
  [[ "$branch" != main ]] || return 1
  # A branch made from origin/main tracks main until it is pushed.
  upstream="$(git -C "$1" config "branch.$branch.merge")" || return 1
  [[ "$upstream" != refs/heads/main ]] || return 1
  [[ "$(git -C "$1" for-each-ref --format='%(upstream:track)' "refs/heads/$branch")" == "[gone]" ]] \
    || git -C "$1" merge-base --is-ancestor "$branch" origin/main 2>/dev/null
}

case "${1:-}" in
  "")
    rm -rf "$SCRUNCH_BUILD_ROOT"
    echo "Removed $SCRUNCH_BUILD_ROOT"
    ;;
  --merged)
    base="${SCRUNCH_BUILD_BASE:-$HOME/Library/Developer/Xcode/DerivedData}"
    for root in "$base"/scrunch-*; do
      [[ -f "$root/.checkout" ]] || continue
      checkout="$(cat "$root/.checkout")"
      if [[ ! -d "$checkout" ]]; then
        reason="$checkout no longer exists"
      elif merged "$checkout"; then
        reason="the branch of $checkout is merged"
      else
        continue
      fi
      rm -rf "$root"
      echo "Removed $root: $reason"
    done
    ;;
  *)
    echo "Usage: scripts/clean-build.sh [--merged]" >&2
    exit 2
    ;;
esac
