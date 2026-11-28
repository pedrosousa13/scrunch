#!/usr/bin/env bash
# Checks dependency licenses, builds the engine and the app, runs Rust and Swift tests,
# and checks the app entitlements.
set -euo pipefail
cd "$(dirname "$0")/.."

if ! command -v cargo-deny >/dev/null; then
  echo "cargo-deny is missing. Install it with: cargo install cargo-deny --locked" >&2
  exit 1
fi

echo "==> Licenses"
cargo deny check licenses

echo "==> Rust tests"
cargo test --workspace

echo "==> Engine for Swift"
scripts/build-engine.sh

echo "==> Swift tests"
swift test --package-path app

echo "==> App build"
(cd app && xcodegen generate --quiet)
xcodebuild -project app/Scrunch.xcodeproj -scheme Scrunch -configuration Debug \
  -derivedDataPath build/DerivedData -quiet build

echo "==> Entitlements"
scripts/check-entitlements.sh
scripts/check-entitlements.sh build/DerivedData/Build/Products/Debug/Scrunch.app

echo "All tests passed."
