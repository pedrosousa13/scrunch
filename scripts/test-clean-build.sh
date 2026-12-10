#!/usr/bin/env bash
# Tests scripts/clean-build.sh (#195). With no argument it deletes this checkout's build root.
# With --merged it deletes the roots of checkouts that are gone or whose branch is merged (an
# ancestor of origin/main, or its upstream branch is gone and origin/main has its changes), and
# keeps every other root. It refuses a root that is not a Scrunch build root, and it does not
# delete the fuzz corpus. The checkouts are worktrees of a throwaway clone and the roots live in
# a temporary SCRUNCH_BUILD_BASE; nothing here builds or touches the network.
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

# A remote with main, a clone of it, and branches pushed to the remote. Each branch commit
# changes a file, so git can compare its patch with the commits on main.
g init -q --bare "$tmp/remote.git"
g clone -q "$tmp/remote.git" "$tmp/repo" 2>/dev/null
g -C "$tmp/repo" commit -q --allow-empty -m base
g -C "$tmp/repo" push -q origin main
# change <checkout> <name>: commits a new file with that name in the checkout.
change() {
  echo "$2" >"$1/$2"
  g -C "$1" add "$2"
  g -C "$1" commit -q -m "$2"
}
for branch in merged squashed gone unmerged extra open; do
  g -C "$tmp/repo" worktree add -q -b "$branch" "$tmp/$branch" main
  change "$tmp/$branch" "$branch-1"
  change "$tmp/$branch" "$branch-2"
  g -C "$tmp/$branch" push -q -u origin "$branch" 2>/dev/null
done
# merged: main moves to it. squashed and extra: main gets their changes as one squashed
# commit, as a squash merge on GitHub does; extra then gets a commit that is not on main.
# gone and unmerged: their remote branch is deleted, as GitHub does on merge; gone's commits
# are copied onto main one by one, unmerged's are not.
g -C "$tmp/repo" push -q origin merged:main
g -C "$tmp/repo" pull -q --ff-only origin main
for branch in squashed extra; do
  g -C "$tmp/repo" merge -q --squash "$branch" >/dev/null 2>&1
  g -C "$tmp/repo" commit -q -m "Squash $branch"
done
g -C "$tmp/repo" cherry-pick "$(g -C "$tmp/repo" merge-base main gone)..gone" >/dev/null
g -C "$tmp/repo" push -q origin main
change "$tmp/extra" extra-3
for branch in squashed gone unmerged extra; do g -C "$tmp/repo" push -q origin --delete "$branch"; done
g -C "$tmp/repo" fetch -q --prune origin
# fresh: a new branch on main, never pushed. main: the clone itself.
g -C "$tmp/repo" worktree add -q -b fresh "$tmp/fresh" origin/main
# empty: a new branch on main, pushed with no commit of its own. It is an ancestor of main.
g -C "$tmp/repo" worktree add -q -b empty "$tmp/empty" origin/main
g -C "$tmp/empty" push -q -u origin empty 2>/dev/null
mkdir "$tmp/vanished"

# root <checkout>: the root made below for that checkout.
root() { echo "$SCRUNCH_BUILD_BASE/scrunch-$1-test"; }
for checkout in merged squashed gone unmerged extra open fresh empty repo vanished; do
  mkdir -p "$(root "$checkout")/target"
  printf '%s\n' "$tmp/$checkout" >"$(root "$checkout")/.checkout"
done
rm -rf "$tmp/vanished"
mkdir -p "$SCRUNCH_BUILD_BASE/scrunch-unmarked" "$SCRUNCH_BUILD_BASE/Scrunch-xcode"

out="$(scripts/clean-build.sh --merged 2>&1)" || flunk "clean-build.sh --merged failed: $out"
for checkout in merged squashed gone vanished; do
  if [[ -e "$(root "$checkout")" ]]; then
    flunk "--merged kept the root of $checkout"
  else
    pass "--merged deleted the root of $checkout"
  fi
done
# unmerged and extra: their upstream is gone, but they have commits that main does not have.
# empty: pushed, with no commit of its own yet.
for checkout in unmerged extra open fresh empty repo; do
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

# This checkout's own root, for the tests below: the copy of the scripts in open.
mkdir -p "$tmp/open/scripts"
cp scripts/build-dir.sh scripts/clean-build.sh "$tmp/open/scripts/"
own="$(bash -c 'source "$1" && build_root_mark && mkdir -p "$SCRUNCH_BUILD_ROOT/target" &&
  echo "$SCRUNCH_BUILD_ROOT"' _ "$tmp/open/scripts/build-dir.sh")"

# The guard. rm is a stub here that only logs what it was asked to delete, so a broken guard
# cannot delete /, $HOME or anything else outside the temporary folder.
mkdir -p "$tmp/stub"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"$RM_LOG"\n' >"$tmp/stub/rm"
chmod +x "$tmp/stub/rm"
export RM_LOG="$tmp/rm.log"
# stubbed <root> [<script>]: runs clean-build.sh (open's copy by default) with that
# SCRUNCH_BUILD_ROOT and the stub rm, from a folder outside the checkout and the base.
stubbed() {
  : >"$RM_LOG"
  (cd "$tmp/elsewhere" &&
    PATH="$tmp/stub:$PATH" SCRUNCH_BUILD_ROOT="$1" "${2:-$tmp/open/scripts/clean-build.sh}" 2>&1)
}
# refused <what> <root> [<script>]: checks that clean-build.sh refuses to delete the root.
refused() {
  local out status=0
  out="$(stubbed "$2" "${3:-}")" || status=$?
  if ((status != 0)) && [[ ! -s "$RM_LOG" && "$out" == *Refusing* ]]; then
    pass "it refuses to delete $1"
  else
    flunk "it did not refuse to delete $1 ($2), exit $status: $out $(cat "$RM_LOG")"
  fi
}
mark() { mkdir -p "$1" && echo "$tmp/open" >"$1/.checkout"; }
mark "$tmp/elsewhere/scrunch-outside"
mark "$SCRUNCH_BUILD_BASE/other"
ln -s "$tmp/elsewhere/scrunch-outside" "$SCRUNCH_BUILD_BASE/scrunch-link"
mark "$SCRUNCH_BUILD_BASE/scrunch-holder"
mkdir -p "$SCRUNCH_BUILD_BASE/scrunch-holder/checkout/scripts"
cp scripts/build-dir.sh scripts/clean-build.sh "$SCRUNCH_BUILD_BASE/scrunch-holder/checkout/scripts/"
refused / /
refused "\$HOME" "$HOME"
refused "the base folder" "$SCRUNCH_BUILD_BASE"
refused "a scrunch- folder outside the base folder" "$tmp/elsewhere/scrunch-outside"
refused "a path that leaves the base folder with .." "$SCRUNCH_BUILD_BASE/scrunch-unmarked/../.."
refused "a link in the base folder to a folder outside it" "$SCRUNCH_BUILD_BASE/scrunch-link"
refused "a folder in the base folder with no .checkout marker" "$SCRUNCH_BUILD_BASE/scrunch-unmarked"
refused "a folder in the base folder not named scrunch-*" "$SCRUNCH_BUILD_BASE/other"
refused "a root that holds the checkout" "$SCRUNCH_BUILD_BASE/scrunch-holder" \
  "$SCRUNCH_BUILD_BASE/scrunch-holder/checkout/scripts/clean-build.sh"
# An empty SCRUNCH_BUILD_ROOT is unset: the script deletes this checkout's root, not the
# folder it runs in.
out="$(stubbed "")" || flunk "with an empty SCRUNCH_BUILD_ROOT, clean-build.sh failed: $out"
if [[ "$(cat "$RM_LOG")" == "-rf $own" ]]; then
  pass "with an empty SCRUNCH_BUILD_ROOT, it deletes only this checkout's root"
else
  flunk "with an empty SCRUNCH_BUILD_ROOT, it deleted: $(cat "$RM_LOG")"
fi

# The fuzz corpus: scripts/fuzz.sh runs in engine and keeps new inputs in the checkout, in
# engine/fuzz/local-corpus, not in the build root, so a clean does not delete them.
if grep -qx '  corpus="fuzz/local-corpus/$target"' scripts/fuzz.sh; then
  pass "scripts/fuzz.sh keeps the corpus in the checkout"
else
  flunk "scripts/fuzz.sh does not keep the corpus in engine/fuzz/local-corpus"
fi
mkdir -p "$tmp/open/engine/fuzz/local-corpus"
echo input >"$tmp/open/engine/fuzz/local-corpus/input"

# No argument: deletes the root of the checkout the script is in, and not the fuzz corpus.
out="$("$tmp/open/scripts/clean-build.sh" 2>&1)" || flunk "clean-build.sh failed: $out"
if [[ ! -e "$own" && -e "$(root repo)" ]]; then
  pass "with no argument, it deletes only this checkout's root"
else
  flunk "with no argument, it did not delete $own alone"
fi
if [[ -f "$tmp/open/engine/fuzz/local-corpus/input" ]]; then
  pass "the fuzz corpus survives a clean"
else
  flunk "clean-build.sh deleted the fuzz corpus"
fi

exit "$fail"
