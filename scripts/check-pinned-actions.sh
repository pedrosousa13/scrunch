#!/usr/bin/env bash
# Checks that every action a workflow uses is pinned to a full commit SHA, with its version in
# a trailing comment (#23): `uses: owner/repo@<40 hex> # v1.2.3`. A tag or branch can be moved
# to other code; a commit SHA cannot. Dependabot (.github/dependabot.yml) bumps the SHA and the
# comment together. A local action (`uses: ./path`) is in this repo and needs no pin.
#
# check-pinned-actions.sh [workflow file...]: checks the files given, or by default every
# .github/workflows/*.yml and *.yaml. Run by scripts/test.sh.
set -euo pipefail
cd "$(dirname "$0")/.."

files=("$@")
if ((${#files[@]} == 0)); then
  while IFS= read -r f; do files+=("$f"); done < <(git ls-files '.github/workflows/*.yml' '.github/workflows/*.yaml')
fi
if ((${#files[@]} == 0)); then
  echo "No workflow files to check." >&2
  exit 1
fi

pinned='^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*["'\'']?[A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+@[0-9a-f]{40}["'\'']?[[:space:]]+#[[:space:]]*v?[0-9]+(\.[0-9]+)*[[:space:]]*$'
local_action='^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*["'\'']?\./'

bad=0
for f in "${files[@]}"; do
  while IFS= read -r hit; do
    line="${hit#*:}"
    if [[ "$line" =~ $pinned || "$line" =~ $local_action ]]; then continue; fi
    echo "$f:${hit%%:*}: not pinned to a commit SHA with a version comment:$line" >&2
    bad=1
  done < <(grep -nE '^[[:space:]]*(-[[:space:]]+)?uses:' "$f" || true)
done

if ((bad)); then
  cat >&2 <<'MSG'
Pin each action to the commit of a release tag at least two weeks old, with the tag in a comment:
  git ls-remote https://github.com/<owner>/<repo> 'refs/tags/<tag>' 'refs/tags/<tag>^{}'
(use the ^{} line when there is one: it is the commit of an annotated tag), then write
  uses: <owner>/<repo>@<sha> # <tag>
MSG
  exit 1
fi
echo "Every action in ${#files[@]} workflow file(s) is pinned to a commit SHA."
