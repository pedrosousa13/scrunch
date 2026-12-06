#!/usr/bin/env bash
# Deletes build output that scripts/build-dir.sh put outside the checkout (#195).
# Usage: scripts/clean-build.sh            deletes this checkout's build root.
#        scripts/clean-build.sh --merged   deletes the build roots, in the base folder, of
#                                          checkouts that no longer exist or whose branch is
#                                          merged into origin/main (see merged below).
# --merged keeps the root of a checkout on main, on a detached HEAD, or on a branch that was
# never pushed (one made from origin/main tracks main until then), and every folder with no
# .checkout marker, such as Xcode's own DerivedData.
# Branches are squash merged and deleted on GitHub: run git fetch --prune origin first, so a
# merged branch's upstream shows as gone.
# It deletes only a scrunch-* folder directly in the base folder (${SCRUNCH_BUILD_BASE:-the
# DerivedData folder}) that has a .checkout marker. It refuses an empty path, /, $HOME, a
# checkout and any folder that holds one, so a wrong SCRUNCH_BUILD_ROOT cannot delete them.
# The fuzz corpus is in the checkout (scripts/fuzz.sh), so it is not deleted.
set -euo pipefail
source "$(dirname "$0")/build-dir.sh"
base="${SCRUNCH_BUILD_BASE:-$HOME/Library/Developer/Xcode/DerivedData}"

# physical <dir>: the folder's path with symlinks resolved; fails if it does not exist.
physical() { [[ -n "$1" ]] && (cd "$1" 2>/dev/null && pwd -P); }

# refuse <root> <why>: says why the root is not deleted and fails.
refuse() {
  echo "Refusing to delete '$1': $2" >&2
  return 1
}

# remove <root> [<checkout>]: deletes the root if it is a Scrunch build root, as described
# above: a scrunch-* folder directly in the base folder, with a .checkout marker, that is not
# and does not hold a checkout.
remove() {
  local root real base_real checkout
  root="$1"
  [[ -n "$root" ]] || refuse "$root" "the path is empty" || return
  if [[ ! -e "$root" && ! -L "$root" ]]; then
    echo "Nothing to remove at $root"
    return 0
  fi
  real="$(physical "$root")" || refuse "$root" "it is not a folder" || return
  base_real="$(physical "$base")" || refuse "$root" "the base folder $base does not exist" || return
  [[ "$base_real" != / && "$real" != / ]] || refuse "$root" "it is /" || return
  [[ "$real" != "$(physical "$HOME" || echo "$HOME")" ]] || refuse "$root" "it is \$HOME" || return
  [[ "$(dirname "$real")" == "$base_real" ]] \
    || refuse "$root" "it is not a folder directly in $base" || return
  [[ "$(basename "$real")" == scrunch-* ]] \
    || refuse "$root" "its name does not start with scrunch-" || return
  [[ -f "$real/.checkout" ]] || refuse "$root" "it has no .checkout marker" || return
  for checkout in "$_scrunch_checkout" "${2:-$_scrunch_checkout}"; do
    checkout="$(physical "$checkout" || echo "$checkout")"
    if [[ "$checkout" == "$real" || "$checkout" == "$real"/* ]]; then
      refuse "$root" "it is, or holds, the checkout $checkout" || return
    fi
  done
  rm -rf "$real"
  echo "Removed $root"
}

# merged <checkout>: succeeds if the checkout's branch was pushed and then merged into
# origin/main: the branch is an ancestor of origin/main, or its upstream branch is gone and
# origin/main has every change on it. A change counts as on origin/main if it has a commit
# with the same patch (git cherry): one of the branch's commits, or all of them as one
# squashed commit. A branch whose upstream is gone with a change not on origin/main is kept.
merged() {
  local branch upstream
  branch="$(git -C "$1" symbolic-ref --short -q HEAD)" || return 1
  [[ "$branch" != main ]] || return 1
  # A branch made from origin/main tracks main until it is pushed.
  upstream="$(git -C "$1" config "branch.$branch.merge")" || return 1
  [[ "$upstream" != refs/heads/main ]] || return 1
  git -C "$1" merge-base --is-ancestor "$branch" origin/main 2>/dev/null && return 0
  [[ "$(git -C "$1" for-each-ref --format='%(upstream:track)' "refs/heads/$branch")" == "[gone]" ]] \
    || return 1
  on_main "$1" "$branch" || on_main "$1" "$(squashed "$1" "$branch")"
}

# on_main <checkout> <commit>: every commit from origin/main to it has an equal patch there.
on_main() {
  local out
  [[ -n "$2" ]] || return 1
  out="$(git -C "$1" cherry origin/main "$2" 2>/dev/null)" || return 1
  [[ "$out" != "+"* && "$out" != *$'\n+'* ]]
}

# squashed <checkout> <branch>: a commit, on no branch, with the branch's changes since it
# left origin/main as one patch, as a squash merge makes.
squashed() {
  local fork
  fork="$(git -C "$1" merge-base origin/main "$2")" || return 1
  GIT_AUTHOR_NAME=clean-build GIT_AUTHOR_EMAIL=clean-build@localhost \
    GIT_COMMITTER_NAME=clean-build GIT_COMMITTER_EMAIL=clean-build@localhost \
    git -C "$1" commit-tree "$2^{tree}" -p "$fork" -m squashed
}

case "${1:-}" in
  "")
    remove "$SCRUNCH_BUILD_ROOT"
    ;;
  --merged)
    status=0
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
      echo "$reason"
      remove "$root" "$checkout" || status=1
    done
    exit "$status"
    ;;
  *)
    echo "Usage: scripts/clean-build.sh [--merged]" >&2
    exit 2
    ;;
esac
