#!/usr/bin/env bash
# Waits for the CI run of a branch's current head commit and exits with its result (#58).
#
#   scripts/wait-for-ci.sh <branch>
#
# Right after a push or `gh pr update-branch`, GitHub has not made the new run yet, so
# `gh run list --branch <branch> --limit 1` returns the run of the previous head. This script
# reads the head SHA from GitHub, polls until a run for that SHA exists, then watches it. Run it
# in the background. Settings: SCRUNCH_CI_POLL (seconds between polls, default 30),
# SCRUNCH_CI_WAIT_CAP (seconds to wait for the run to appear, default 300) and
# SCRUNCH_CI_WATCH_INTERVAL (seconds between `gh run watch` refreshes, default 60). gh's own
# default of 3 s spends about 2,000 API calls an hour per watcher, and several watchers at once
# used up the 5,000-an-hour limit on 2026-12-09.
set -euo pipefail

repo="pedrosousa13/scrunch"
branch="${1:?usage: scripts/wait-for-ci.sh <branch>}"
poll="${SCRUNCH_CI_POLL:-30}"
watch_interval="${SCRUNCH_CI_WATCH_INTERVAL:-60}"
wait_cap="${SCRUNCH_CI_WAIT_CAP:-300}"

if ! sha="$(gh api "repos/$repo/branches/$branch" --jq .commit.sha)"; then
  echo "Could not read the head of $branch on GitHub. Is it pushed?" >&2
  exit 1
fi
echo "Waiting for the CI run of $branch at $sha"

waited=0
while :; do
  run_id="$(gh run list -R "$repo" --branch "$branch" --limit 20 \
    --json databaseId,headSha --jq "map(select(.headSha == \"$sha\")) | .[0].databaseId // empty")"
  [[ -n "$run_id" ]] && break
  if ((waited >= wait_cap)); then
    echo "No CI run for $sha on $branch after ${wait_cap} s." >&2
    exit 1
  fi
  sleep "$poll"
  waited=$((waited + poll))
done

echo "Watching run $run_id"
exec gh run watch "$run_id" -R "$repo" --interval "$watch_interval" --exit-status
