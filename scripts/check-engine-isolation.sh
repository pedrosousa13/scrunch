#!/usr/bin/env bash
# Asserts that only the decoder helper links the engine: no executable in the app outside
# Contents/XPCServices has engine symbols, and the helper does. Ghostscript (#134) is inside the
# engine: its entry point, scrunch_gs_run, must be in the helper and nowhere else.
# Also asserts that no Mach-O outside Contents/XPCServices imports a system entry point that
# parses image, PDF or video bytes (#156), so untrusted files decode only in the helper.
# Usage: check-engine-isolation.sh Scrunch.app
set -euo pipefail

app="$1"
helper="$app/Contents/XPCServices/ScrunchDecoder.xpc/Contents/MacOS/ScrunchDecoder"

# The decoding entry points, as the linker names them: C functions with a leading underscore,
# Objective-C classes as _OBJC_CLASS_$_<name>. This is the one list; add new ones here.
# shellcheck disable=SC2016 # the $ in a class symbol is literal
decoding_symbols=(
  _CGImageSourceCreateWithData
  _CGImageSourceCreateWithURL
  _CGImageSourceCreateWithDataProvider
  _CGImageSourceCreateIncremental
  _CGPDFDocumentCreateWithURL
  _CGPDFDocumentCreateWithProvider
  _VTDecompressionSessionCreate
  '_OBJC_CLASS_$_PDFDocument'
  '_OBJC_CLASS_$_AVAsset'
  '_OBJC_CLASS_$_AVURLAsset'
  '_OBJC_CLASS_$_AVAssetReader'
  '_OBJC_CLASS_$_NSBitmapImageRep'
  '_OBJC_CLASS_$_CIImage'
)

# Imports the check allows, as "<path in the app> <symbol>", each with the issue that allowed it.
# #156: Sparkle's installer launcher draws the app icon into an empty NSBitmapImageRep for its
# authorization prompt (SUInstallerLauncher.m); it parses no file bytes with it.
# shellcheck disable=SC2016
allowed_imports=(
  'Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Installer.xpc/Contents/MacOS/Installer _OBJC_CLASS_$_NSBitmapImageRep'
)

# Symbols of every Mach-O file in the app outside the helper. Read into a variable, not piped
# into grep -q, so an early exit cannot turn a match into a pipefail false pass.
fail=0
symbols=""
while IFS= read -r -d '' file; do
  if [[ "$(file -b "$file")" == *Mach-O* ]]; then
    symbols+="$(nm -a "$file" 2>/dev/null || true)"$'\n'
    imports=" $(nm -u "$file" 2>/dev/null | tr '\n' ' ' || true)"
    for symbol in "${decoding_symbols[@]}"; do
      if [[ "$imports" == *" $symbol "* ]]; then
        relative="${file#"$app"/}"
        allowed=0
        for entry in ${allowed_imports[@]+"${allowed_imports[@]}"}; do
          [[ "$entry" == "$relative $symbol" ]] && allowed=1
        done
        if ((!allowed)); then
          echo "FAIL: $app: $relative imports $symbol, a decoder: decode in the decoder helper"
          fail=1
        fi
      fi
    done
  fi
done < <(find "$app" -path "$app/Contents/XPCServices" -prune -o -type f -print0)

if grep -q uniffi_scrunch_engine <<<"$symbols"; then
  echo "FAIL: $app: engine symbols found outside the decoder helper"
  fail=1
fi
if grep -q scrunch_gs_run <<<"$symbols"; then
  echo "FAIL: $app: Ghostscript found outside the decoder helper"
  fail=1
fi
helper_symbols="$(nm -a "$helper" 2>/dev/null || true)"
if ! [[ -f "$helper" ]] || ! grep -q uniffi_scrunch_engine_fn_func_decode <<<"$helper_symbols"; then
  echo "FAIL: $app: the decoder helper does not link the engine"
  fail=1
fi
if ! grep -q scrunch_gs_run <<<"$helper_symbols"; then
  echo "FAIL: $app: the decoder helper does not link Ghostscript"
  fail=1
fi
[[ $fail -eq 0 ]] && echo "engine and decoders only in the helper: ok"
exit $fail
