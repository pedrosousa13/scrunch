#!/usr/bin/env bash
# Tests the release script's cask, appcast and preconditions, tests the entitlements check,
# checks dependency licenses, builds the engine and the app, proves that a badly signed update
# is rejected, runs Rust and Swift tests, runs the integration tests against the real decoder
# helper, and checks entitlements.
set -euo pipefail
cd "$(dirname "$0")/.."

if ! command -v cargo-deny >/dev/null; then
  echo "cargo-deny is missing. Install it with: cargo install cargo-deny --locked" >&2
  exit 1
fi

echo "==> Release script (cask rendering and preconditions)"
scripts/release/test-release.sh

echo "==> Entitlements check (fake apps: network only in Sparkle's downloader)"
scripts/test-check-entitlements.sh

echo "==> Licenses"
cargo deny check licenses

echo "==> Rust tests (includes replaying the fuzz corpus)"
cargo test --workspace

echo "==> Engine for Swift"
scripts/build-engine.sh

echo "==> Swift tests"
swift test --package-path app

echo "==> App build"
(cd app && xcodegen generate --quiet)
xcodebuild -project app/Scrunch.xcodeproj -scheme Scrunch -configuration Debug \
  -derivedDataPath build/DerivedData -quiet build

echo "==> Sparkle rejects unsigned and badly signed updates (throwaway key, no keychain)"
scripts/release/test-update-signature.sh

echo "==> Integration tests (inside Scrunch.app, against the real decoder helper)"
# A separate build: building for testing adds test-only entitlements, such as read access to
# the whole disk, that the entitlements check below must not see.
xcodebuild -project app/Scrunch.xcodeproj -scheme Scrunch -configuration Debug \
  -derivedDataPath build/DerivedDataTests -quiet test

echo "==> Entitlements"
app=build/DerivedData/Build/Products/Debug/Scrunch.app
scripts/check-entitlements.sh
scripts/check-entitlements.sh "$app"

echo "==> The app does not link the engine; only the decoder helper does"
scripts/check-engine-isolation.sh "$app"
# The check must also catch a leak: an app with the engine linked outside the helper fails.
leak="$(mktemp -d)"
trap 'rm -rf "$leak"' EXIT
mkdir -p "$leak/Leaky.app/Contents/MacOS"
cp "$app/Contents/XPCServices/ScrunchDecoder.xpc/Contents/MacOS/ScrunchDecoder" "$leak/Leaky.app/Contents/MacOS/"
if out="$(scripts/check-engine-isolation.sh "$leak/Leaky.app")" \
  || ! grep -q "engine symbols found outside the decoder helper" <<<"$out"; then
  echo "FAIL: check-engine-isolation.sh did not catch an app that links the engine"
  exit 1
fi
echo "engine isolation check catches a leak: ok"

echo "All tests passed."
