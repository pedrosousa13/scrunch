# oxipng, patched for Scrunch

This folder is oxipng 10.2.1 as published on crates.io (MIT, see `LICENSE`), with the changes
below. The root `Cargo.toml` uses it in place of the crates.io release (`[patch.crates-io]`).

Left out of the published crate: the README, changelog, manual, security policy and
benchmarks, and their entries in `Cargo.toml`. Nothing else in the first commit differs.

## Changes

A zenflate deflate back end (#183), small enough to offer upstream:

- `Deflater::Zenflate { compression }`, behind a new `zenflate` feature: zenflate 0.5.0
  (MIT OR Apache-2.0, pure Rust) in its libdeflate-compatible mode, which writes the same bytes
  as `Libdeflater` at the same level (`src/deflate/zenflate_oxipng.rs`).
- The filter trials and reductions follow the main deflater: with `Zenflate` they use
  `Zenflate` at the level oxipng picks for them, where they used `Libdeflater` before
  (`Deflater::level`, `Deflater::at_level`).
- `Options::stop`, a `StopToken` that wraps an `enough::Stop`. Once it says stop, oxipng starts
  no new trial, as when the timeout has passed, and a running `Zenflate` compression stops at
  its next check. The timeout itself still only stops oxipng between trials.
- `Deadline::new` takes the stop token as a second argument.

`add_icc_profile` still uses `Libdeflater` at level 1: the engine does not call it.
