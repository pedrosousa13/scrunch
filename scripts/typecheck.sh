#!/usr/bin/env bash
# Lints the Rust workspace, type-checks the Swift package, including tests, and then checks the
# width of the comment and doc lines this branch adds (scripts/check-line-width.sh). The width
# check runs last, so a long comment does not hide the clippy or Swift results.
set -euo pipefail
cd "$(dirname "$0")/.."

cargo fmt --all -- --check
cargo clippy --locked --workspace --all-targets -- -D warnings
scripts/build-engine.sh
swift build --package-path app --build-tests
scripts/check-line-width.sh
echo "Typecheck passed."
