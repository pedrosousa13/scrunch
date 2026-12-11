#!/usr/bin/env bash
# Tests the two checks that keep decoding of untrusted files in the decoder helper (#156):
# - scripts/check-engine-isolation.sh on a fake app: a tiny Mach-O outside Contents/XPCServices
#   that imports CGImageSourceCreateWithData fails the check; a clean app passes, and the helper
#   may import it.
# - scripts/check-decode-sources.sh on a throwaway git repo: an NSImage(data:) call outside the
#   helper targets fails with its file and line; a clean tree passes; an opt-out comment that
#   names an issue clears that line only.
# No -e: a case that fails must not stop the run, so every case reports its result.
set -uo pipefail
cd "$(dirname "$0")/.." || exit

fail=0
pass() { echo "ok: $1"; }
flunk() { echo "FAIL: $1"; fail=1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# expect <name> <status: pass|fail> <text the output must contain, or ""> <command...>
expect() {
  local name="$1" want="$2" text="$3" out status=0
  shift 3
  out="$("$@" 2>&1)" || status=$?
  if [[ "$want" == pass && $status -ne 0 ]]; then
    flunk "$name: expected to pass, exit $status: $out"
  elif [[ "$want" == fail && $status -eq 0 ]]; then
    flunk "$name: expected to fail, passed: $out"
  elif [[ -n "$text" && "$out" != *"$text"* ]]; then
    flunk "$name: output does not contain '$text': $out"
  else
    pass "$name"
  fi
}

echo "--> Mach-O check (scripts/check-engine-isolation.sh)"
# The helper defines the engine's decode symbol and Ghostscript's entry point (#134), and imports
# ImageIO's decoder: all are allowed in Contents/XPCServices.
cat >"$tmp/helper.c" <<'EOF'
extern void *CGImageSourceCreateWithData(void *, void *);
void uniffi_scrunch_engine_fn_func_decode(void) {}
void scrunch_gs_run(void) {}
int main(void) { return CGImageSourceCreateWithData(0, 0) != 0; }
EOF
# An app executable with Ghostscript in it, and a helper with the engine but no Ghostscript.
cat >"$tmp/ghostscript.c" <<'EOF'
void scrunch_gs_run(void) {}
int main(void) { return 0; }
EOF
cat >"$tmp/no-ghostscript.c" <<'EOF'
void uniffi_scrunch_engine_fn_func_decode(void) {}
int main(void) { return 0; }
EOF
cat >"$tmp/clean.c" <<'EOF'
int main(void) { return 0; }
EOF
cat >"$tmp/leaky.c" <<'EOF'
extern void *CGImageSourceCreateWithData(void *, void *);
int main(void) { return CGImageSourceCreateWithData(0, 0) != 0; }
EOF
bin="$tmp/bin"
mkdir -p "$bin"
clang -o "$bin/helper" "$tmp/helper.c" -framework ImageIO
clang -o "$bin/clean" "$tmp/clean.c"
clang -o "$bin/leaky" "$tmp/leaky.c" -framework ImageIO
clang -o "$bin/ghostscript" "$tmp/ghostscript.c"
clang -o "$bin/no-ghostscript" "$tmp/no-ghostscript.c"
cat >"$tmp/bitmap.m" <<'EOF'
#import <AppKit/AppKit.h>
int main(void) { return [NSBitmapImageRep class] == nil; }
EOF
clang -o "$bin/bitmap" "$tmp/bitmap.m" -framework AppKit

# fake_app <name> <main executable> [<path in the app> <executable>]: an app with that
# executable, the fake helper and, if given, one more executable at that path.
fake_app() {
  local app="$tmp/$1/Scrunch.app"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/XPCServices/ScrunchDecoder.xpc/Contents/MacOS"
  cp "$2" "$app/Contents/MacOS/Scrunch"
  cp "$bin/helper" "$app/Contents/XPCServices/ScrunchDecoder.xpc/Contents/MacOS/ScrunchDecoder"
  if [[ $# -eq 4 ]]; then
    mkdir -p "$(dirname "$app/$3")"
    cp "$4" "$app/$3"
  fi
  echo "$app"
}
installer=Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Installer.xpc/Contents/MacOS
other=Contents/Frameworks/Other.framework/Versions/B/XPCServices/Installer.xpc/Contents/MacOS
expect "clean app passes; the helper may import a decoder" pass "" \
  scripts/check-engine-isolation.sh "$(fake_app clean "$bin/clean")"
expect "app that imports CGImageSourceCreateWithData outside the helper fails" fail \
  "Contents/MacOS/Scrunch imports _CGImageSourceCreateWithData" \
  scripts/check-engine-isolation.sh "$(fake_app leaky "$bin/leaky")"
expect "app that links Ghostscript outside the helper fails" fail \
  "Ghostscript found outside the decoder helper" \
  scripts/check-engine-isolation.sh "$(fake_app ghostscript "$bin/ghostscript")"
no_ghostscript="$(fake_app no-ghostscript "$bin/clean")"
cp "$bin/no-ghostscript" "$no_ghostscript/Contents/XPCServices/ScrunchDecoder.xpc/Contents/MacOS/ScrunchDecoder"
expect "a helper without Ghostscript fails" fail "the decoder helper does not link Ghostscript" \
  scripts/check-engine-isolation.sh "$no_ghostscript"
expect "Sparkle's installer may import NSBitmapImageRep" pass "" \
  scripts/check-engine-isolation.sh "$(fake_app sparkle "$bin/clean" "$installer/Installer" "$bin/bitmap")"
expect "the allowed import at another path fails" fail "$other/Installer imports" \
  scripts/check-engine-isolation.sh "$(fake_app other "$bin/clean" "$other/Installer" "$bin/bitmap")"

echo "--> Swift source check (scripts/check-decode-sources.sh)"
# new_repo <name>: a throwaway git repo in $repo.
new_repo() {
  repo="$tmp/$1"
  mkdir -p "$repo"
  git -C "$repo" init -q
}
# add <file> <line...>: writes the lines to the file in $repo and stages it.
add() {
  mkdir -p "$(dirname "$repo/$1")"
  printf '%s\n' "${@:2}" >"$repo/$1"
  git -C "$repo" add "$1"
}

new_repo clean
add app/Scrunch/View.swift 'import AppKit' '// No NSImage(data:) here: it wraps raw RGBA.' \
  'let image = NSImage(size: .zero)'
add app/Sources/ScrunchDecoderService/Decode.swift 'let image = NSImage(data: bytes)'
expect "clean tree passes; the helper may decode" pass "" scripts/check-decode-sources.sh "$repo"

new_repo leaky
add app/Scrunch/View.swift 'import AppKit' 'let image = NSImage(data: bytes)'
expect "NSImage(data:) outside the helper fails with file and line" fail \
  "app/Scrunch/View.swift:2:" scripts/check-decode-sources.sh "$repo"

new_repo opt-out
add app/Scrunch/View.swift 'import AppKit' \
  'let image = NSImage(data: bytes) // decode-allowed #123: trusted bundle asset' \
  'let other = NSImage(data: more)'
expect "an opt-out naming an issue does not clear the next line" fail \
  "app/Scrunch/View.swift:3:" scripts/check-decode-sources.sh "$repo"
if scripts/check-decode-sources.sh "$repo" 2>&1 | grep -q "View.swift:2:"; then
  flunk "an opt-out naming an issue clears its line: line 2 still reported"
else
  pass "an opt-out naming an issue clears its line"
fi

new_repo no-issue
add app/Scrunch/View.swift 'let image = NSImage(data: bytes) // decode-allowed'
expect "an opt-out without an issue does not count" fail "app/Scrunch/View.swift:1:" \
  scripts/check-decode-sources.sh "$repo"

# Variants of the listed calls: spaces, a line break, .init, an initializer reference, other
# argument labels. One repo, one file per variant; each is reported where the call starts.
new_repo variants
variant=0
variants=('NSImage (data: bytes)' $'NSImage(\n  data: bytes)' 'NSImage.init(data: bytes)'
  'bytes.map(NSImage.init(data:))' 'NSImage(contentsOfFile: path)' 'PDFDocument.init(url: url)'
  'AVURLAsset.init(url: url)' 'AVAsset (url: url)' 'NSBitmapImageRep.init(data: bytes)')
for call in "${variants[@]}"; do
  variant=$((variant + 1))
  printf '%s\n' 'import AppKit' "let image = $call" >"$repo/V$variant.swift"
done
git -C "$repo" add .
out="$(scripts/check-decode-sources.sh "$repo" 2>&1)"
variant=0
for call in "${variants[@]}"; do
  variant=$((variant + 1))
  if [[ "$out" == *"V$variant.swift:2:"* ]]; then
    pass "variant fails: ${call//$'\n'/ }"
  else
    flunk "variant not reported at V$variant.swift:2: ${call//$'\n'/ }: $out"
  fi
done

new_repo engine-tests
add engine/tests/fixtures/make.swift 'let image = NSImage(contentsOfFile: path)!'
add engine/tests/Other.swift 'let image = NSImage(contentsOfFile: path)!'
out="$(scripts/check-decode-sources.sh "$repo" 2>&1)"
if [[ "$out" == *"engine/tests/Other.swift:1:"* ]]; then
  pass "Swift under engine/tests outside its fixtures folder is checked"
else
  flunk "engine/tests/Other.swift:1 not reported: $out"
fi
if [[ "$out" == *"fixtures/make.swift"* ]]; then
  flunk "the engine's fixture scripts are checked: $out"
else
  pass "the engine's fixture scripts are not checked"
fi

new_repo string-opt-out
add app/Scrunch/View.swift 'let image = NSImage(data: bytes); print("// decode-allowed #1")'
expect "an opt-out inside a string literal does not count" fail "app/Scrunch/View.swift:1:" \
  scripts/check-decode-sources.sh "$repo"

if ((fail)); then
  echo "Some decode isolation check tests failed."
  exit 1
fi
echo "All decode isolation check tests passed."
