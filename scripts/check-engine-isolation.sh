#!/usr/bin/env bash
# Asserts that only the decoder helper links the engine: no executable in the app outside
# Contents/XPCServices has engine symbols, and the helper does.
# Usage: check-engine-isolation.sh Scrunch.app
set -euo pipefail

app="$1"
helper="$app/Contents/XPCServices/ScrunchDecoder.xpc/Contents/MacOS/ScrunchDecoder"

# Symbols of every Mach-O file in the app outside the helper. Read into a variable, not piped
# into grep -q, so an early exit cannot turn a match into a pipefail false pass.
symbols=""
while IFS= read -r -d '' file; do
  if [[ "$(file -b "$file")" == *Mach-O* ]]; then
    symbols+="$(nm -a "$file" 2>/dev/null || true)"$'\n'
  fi
done < <(find "$app" -path "$app/Contents/XPCServices" -prune -o -type f -print0)

fail=0
if grep -q uniffi_scrunch_engine <<<"$symbols"; then
  echo "FAIL: $app: engine symbols found outside the decoder helper"
  fail=1
fi
if ! [[ -f "$helper" ]] || ! grep -q uniffi_scrunch_engine_fn_func_decode <<<"$(nm -a "$helper" 2>/dev/null || true)"; then
  echo "FAIL: $app: the decoder helper does not link the engine"
  fail=1
fi
[[ $fail -eq 0 ]] && echo "engine only in the helper: ok"
exit $fail
