#!/usr/bin/env bash
# Lints the Rust workspace, builds its docs to catch broken intra-doc links, type-checks the Swift
# package, including tests, checks that no tracked file names a competing product
# (scripts/check-competitor-names.sh, #89), and then checks the width of the comment and doc lines
# this branch adds (scripts/check-line-width.sh). The text checks run last, so a long comment does
# not hide the clippy, rustdoc or Swift results. Rustdoc covers private items too: most engine
# modules are private, and their doc links would otherwise go unchecked.
set -euo pipefail
cd "$(dirname "$0")/.."
# Cargo builds into $CARGO_TARGET_DIR and SwiftPM into swiftpm, under the build root (#195).
source scripts/build-dir.sh
build_root_mark

cargo fmt --all -- --check
cargo clippy --locked --workspace --all-targets -- -D warnings
RUSTDOCFLAGS="-D warnings" cargo doc --locked --workspace --no-deps --document-private-items
scripts/build-engine.sh
swift build --package-path app --scratch-path "$SCRUNCH_BUILD_ROOT/swiftpm" --build-tests
scripts/check-competitor-names.sh
scripts/check-line-width.sh
echo "Typecheck passed."
