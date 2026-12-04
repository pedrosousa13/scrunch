#!/usr/bin/env bash
# Fails when Swift code outside the decoder helper calls an API that parses image, PDF or video
# bytes (#156), so untrusted files decode only in the sandboxed helper. Each match is printed as
# file:line. Comment lines do not count. A line opts out only with a comment that names the
# issue that allowed it, for example: // decode-allowed #123
# Test targets are not checked: they never ship and decode only their own fixtures.
# Usage: check-decode-sources.sh [repo root, default: this repo]
set -euo pipefail

root="${1:-$(cd "$(dirname "$0")/.." && pwd)}"

# The calls that decode, as extended regular expressions. This is the one list; add new ones here.
calls=(
  'NSImage\(data:'
  'NSImage\(contentsOf:'
  'NSBitmapImageRep\(data:'
  'CGImageSourceCreate'
  'PDFDocument\('
  'AVURLAsset\('
  'AVAsset\(url:'
)
# The helper targets, where decoding belongs, and the test targets.
excluded='^app/(Decoder|Sources/ScrunchDecoderService|Tests|IntegrationTests)/'

# Without this, a root that is not a git repo would list no files and pass.
git -C "$root" rev-parse --git-dir >/dev/null
pattern="$(IFS='|'; echo "${calls[*]}")"
# One grep over every Swift file outside the excluded targets; grep -H prints file:line:text.
hits="$(cd "$root" && git ls-files -z -- '*.swift' | tr '\0' '\n' | grep -vE "$excluded" \
  | tr '\n' '\0' | xargs -0 grep -HnE "$pattern" | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' \
  | grep -vE '//.*decode-allowed #[0-9]+' || true)"

if [[ -n "$hits" ]]; then
  printf '%s\n' "$hits" | sed 's/^/FAIL: decoding outside the decoder helper: /'
  echo "Decode in the helper, or end the line with // decode-allowed #<issue>."
  exit 1
fi
echo "no decoding calls outside the helper: ok"
