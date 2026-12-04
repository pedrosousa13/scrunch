#!/usr/bin/env bash
# Puts the release's version and headline into the site's index.html, so the hero note and the
# Install heading always name the release the site deploys with. The deploy workflow
# (.github/workflows/appcast.yml) runs it on its copy of website/.
# Usage: stamp-site.sh <index.html> <version> <release notes file>
# The headline is the first bold phrase in the notes ("**Several copied files at once.**"),
# without its final period. Notes with no bold phrase give the headline "What's new".
set -euo pipefail

if [[ $# -ne 3 ]]; then
  echo "Usage: $0 <index.html> <version> <release notes file>" >&2
  exit 2
fi
if ! [[ "$2" =~ ^[0-9]+(\.[0-9]+)*$ ]]; then
  echo "stamp-site.sh: version must be numbers joined by dots, got: $2" >&2
  exit 2
fi

python3 -I - "$@" <<'PY'
import html, re, sys

page_path, version, notes_path = sys.argv[1:]
with open(notes_path, encoding="utf-8") as f:
    match = re.search(r"\*\*(.+?)\*\*", f.read())
headline = match.group(1).strip().rstrip(".") if match else "What's new"

with open(page_path, encoding="utf-8") as f:
    page = f.read()
for marker in ("{{version}}", "{{headline}}"):
    if marker not in page:
        sys.exit(f"stamp-site.sh: {page_path} has no {marker}")
page = page.replace("{{version}}", version).replace("{{headline}}", html.escape(headline, quote=False))
with open(page_path, "w", encoding="utf-8") as f:
    f.write(page)
PY
