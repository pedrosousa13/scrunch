# Preset zones on the drop zone

The drop zone does not show several targets (such as "WebP" or "50%") to drop a file on.

## Why this is out of scope

The drop zone has one job: drop files to shrink them with the current settings. Splitting it
into zones makes every drop a choice and turns the drop zone into a menu the user has to read
while dragging. The product bar is to stay as simple as competitors (#211). One-off changes
after a drop belong on the result capsule (resize, format), and per-drop destination is the
modifier key of #209.

## Prior requests

- #145: "Show preset zones on the drop zone"
