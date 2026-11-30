#!/usr/bin/env bash
# Renders the AppIcon PNGs from the B1 master (docs/design/icon/scrunch-icon-b1.svg) at every macOS
# size. The master is on the macOS 26 icon grid, so each size is the master scaled down, never redrawn.
# Needs rsvg-convert: brew install librsvg
set -euo pipefail
cd "$(dirname "$0")/.."

if ! command -v rsvg-convert >/dev/null; then
  echo "rsvg-convert is missing. Install it with: brew install librsvg" >&2
  exit 1
fi

master=docs/design/icon/scrunch-icon-b1.svg
out=app/Scrunch/Assets.xcassets/AppIcon.appiconset
for size in 16 32 64 128 256 512 1024; do
  rsvg-convert --width "$size" --height "$size" "$master" --output "$out/icon_$size.png"
done
echo "Rendered $out"
