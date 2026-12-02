#!/usr/bin/env bash
# Lints the Rust workspace and type-checks the Swift package, including tests.
set -euo pipefail
cd "$(dirname "$0")/.."

cargo fmt --all -- --check
cargo clippy --locked --workspace --all-targets -- -D warnings
scripts/build-engine.sh
swift build --package-path app --build-tests
echo "Typecheck passed."
