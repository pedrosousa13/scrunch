#!/usr/bin/env bash
# Tests scripts/clean-build.sh (#195). With no argument it deletes this checkout's build root.
# With --merged it deletes the roots of checkouts that are gone or whose branch is merged
# (an ancestor of origin/main, or its upstream branch is gone), and keeps every other root.
# The checkouts are worktrees of a throwaway clone and the roots live in a temporary
# SCRUNCH_BUILD_BASE; nothing here builds or touches the network.
set -euo pipefail
cd "$(dirname "$0")/.."

fail=0
pass() { echo "ok: $1"; }
flunk() { echo "FAIL: $1"; fail=1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
tmp="$(cd "$tmp" && pwd -P)"
export SCRUNCH_BUILD_BASE="$tmp/base"
unset SCRUNCH_BUILD_ROOT
mkdir -p "$SCRUNCH_BUILD_BASE"

g() { git -c user.name=t -c user.email=t@example.com -c init.defaultBranch=main "$@"; }

# A remote with main, a clone of it, and branches pushed to the remote.
g init -q --bare "$tmp/remote.git"
g clone -q "$tmp/remote.git" "$tmp/repo" 2>/dev/null
g -C "$tmp/repo" commit -q --allow-empty -m base
g -C "$tmp/repo" push -q origin main
for branch in merged gone open; do
  g -C "$tmp/repo" worktree add -q -b "$branch" "$tmp/$branch" main
  g -C "$tmp/$branch" commit -q --allow-empty -m "$branch"
  g -C "$tmp/$branch" push -q -u origin "$branch" 2>/dev/null
done
# merged: main moves to it. gone: its remote branch is deleted, as GitHub does on merge.
g -C "$tmp/repo" push -q origin merged:main
g -C "$tmp/repo" push -q origin --delete gone
g -C "$tmp/repo" fetch -q --prune origin
# fresh: a new branch on main, never pushed. main: the clone itself.
g -C "$tmp/repo" worktree add -q -b fresh "$tmp/fresh" origin/main
mkdir "$tmp/vanished"

# root <checkout>: the root made below for that checkout.
root() { echo "$SCRUNCH_BUILD_BASE/scrunch-$1-test"; }
for checkout in merged gone open fresh repo vanished; do
  mkdir -p "$(root "$checkout")/target"
  printf '%s\n' "$tmp/$checkout" >"$(root "$checkout")/.checkout"
done
rm -rf "$tmp/vanished"
mkdir -p "$SCRUNCH_BUILD_BASE/scrunch-unmarked" "$SCRUNCH_BUILD_BASE/Scrunch-xcode"

out="$(scripts/clean-build.sh --merged 2>&1)" || flunk "clean-build.sh --merged failed: $out"
for checkout in merged gone vanished; do
  if [[ -e "$(root "$checkout")" ]]; then
    flunk "--merged kept the root of $checkout"
  else
    pass "--merged deleted the root of $checkout"
  fi
done
for checkout in open fresh repo; do
  if [[ -e "$(root "$checkout")" ]]; then
    pass "--merged kept the root of $checkout"
  else
    flunk "--merged deleted the root of $checkout"
  fi
done
if [[ -d "$SCRUNCH_BUILD_BASE/scrunch-unmarked" && -d "$SCRUNCH_BUILD_BASE/Scrunch-xcode" ]]; then
  pass "--merged keeps folders with no checkout marker"
else
  flunk "--merged deleted a folder with no checkout marker"
fi

# No argument: deletes the root of the checkout the script is in.
mkdir -p "$tmp/open/scripts"
cp scripts/build-dir.sh scripts/clean-build.sh "$tmp/open/scripts/"
own="$(bash -c 'source "$1" && build_root_mark && mkdir -p "$SCRUNCH_BUILD_ROOT/target" &&
  echo "$SCRUNCH_BUILD_ROOT"' _ "$tmp/open/scripts/build-dir.sh")"
out="$("$tmp/open/scripts/clean-build.sh" 2>&1)" || flunk "clean-build.sh failed: $out"
if [[ ! -e "$own" && -e "$(root repo)" ]]; then
  pass "with no argument, it deletes only this checkout's root"
else
  flunk "with no argument, it did not delete $own alone"
fi

exit "$fail"
