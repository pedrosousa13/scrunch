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
# The helper defines the engine's decode symbol and imports ImageIO's decoder: both are allowed
# in Contents/XPCServices.
cat >"$tmp/helper.c" <<'EOF'
extern void *CGImageSourceCreateWithData(void *, void *);
void uniffi_scrunch_engine_fn_func_decode(void) {}
int main(void) { return CGImageSourceCreateWithData(0, 0) != 0; }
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

# fake_app <name> <main executable>: an app with that executable and the fake helper.
fake_app() {
  local app="$tmp/$1/Scrunch.app"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/XPCServices/ScrunchDecoder.xpc/Contents/MacOS"
  cp "$2" "$app/Contents/MacOS/Scrunch"
  cp "$bin/helper" "$app/Contents/XPCServices/ScrunchDecoder.xpc/Contents/MacOS/ScrunchDecoder"
  echo "$app"
}
expect "clean app passes; the helper may import a decoder" pass "" \
  scripts/check-engine-isolation.sh "$(fake_app clean "$bin/clean")"
expect "app that imports CGImageSourceCreateWithData outside the helper fails" fail \
  "Contents/MacOS/Scrunch imports _CGImageSourceCreateWithData" \
  scripts/check-engine-isolation.sh "$(fake_app leaky "$bin/leaky")"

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

if ((fail)); then
  echo "Some decode isolation check tests failed."
  exit 1
fi
echo "All decode isolation check tests passed."
