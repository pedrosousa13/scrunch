#!/usr/bin/env bash
# Checks that engine/fuzz/Cargo.lock is current (#14). The fuzz crate is its own workspace with
# its own lockfile, and a stale one is rewritten by the next fuzz build and shows up as an
# unrelated diff. Run by scripts/test.sh and, before fuzzing, by scripts/fuzz.sh.
#
# cargo metadata may download the manifests of crates the main workspace does not use
# (libfuzzer-sys), so a failure can also mean crates.io was unreachable; the message says both.
set -euo pipefail
cd "$(dirname "$0")/.."

# The refresh command in the message has no --locked on purpose: it is the one that rewrites
# the lockfile.
if ! cargo metadata --locked --format-version 1 --manifest-path engine/fuzz/Cargo.toml >/dev/null; then
  cat >&2 <<'MSG'
engine/fuzz/Cargo.lock is stale, or crates.io could not be reached (see cargo's error above).
If it is stale, refresh it without bumping the crates it shares with the root lockfile:
  cp Cargo.lock engine/fuzz/Cargo.lock
  cargo metadata --format-version 1 --manifest-path engine/fuzz/Cargo.toml >/dev/null
or add only what is missing with: cargo update --manifest-path engine/fuzz/Cargo.toml -p <crate>
MSG
  exit 1
fi
