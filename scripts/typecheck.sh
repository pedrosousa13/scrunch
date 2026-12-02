#!/usr/bin/env bash
# Checks the width of the comment and doc lines this branch adds (scripts/check-line-width.sh),
# lints the Rust workspace and type-checks the Swift package, including tests.
set -euo pipefail
cd "$(dirname "$0")/.."

scripts/check-line-width.sh
cargo fmt --all -- --check
cargo clippy --locked --workspace --all-targets -- -D warnings
scripts/build-engine.sh
swift build --package-path app --build-tests
echo "Typecheck passed."
