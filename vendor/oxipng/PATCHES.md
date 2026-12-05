# oxipng, patched for Scrunch

This folder is oxipng 10.2.1 as published on crates.io (MIT, see `LICENSE`), with the changes
below. The root `Cargo.toml` uses it in place of the crates.io release (`[patch.crates-io]`).

Left out of the published crate, with their entries in `Cargo.toml` (`readme`, the `[[bench]]`
targets):

- `README.md`, `CHANGELOG.md`, `MANUAL.txt` and `SECURITY.md`.
- `benches/`, the benchmarks.
- `.cargo/config.toml`, `.cargo_vcs_info.json` (the upstream commit, 36f3ef8), `.dockerignore`
  and `Cargo.lock`: the workspace's `Cargo.lock` pins the dependencies.

`Cargo.toml.orig`, upstream's own manifest, which Cargo does not read, keeps its `[[bench]]` and
package metadata entries. Every other file is as published, apart from the changes below.

## Changes

A zenflate deflate back end (#183), small enough to offer upstream. All of it is behind a new
`zenflate` feature, so a build without the feature has no new dependency and the API of the
crates.io release:

- `Deflater::Zenflate { compression }`: zenflate 0.5.0 (MIT OR Apache-2.0, pure Rust) in its
  libdeflate-compatible mode, which writes the same bytes as `Libdeflater` at the same level
  (`src/deflate/zenflate_oxipng.rs`).
- The filter trials and reductions follow the main deflater: with `Zenflate` they use
  `Zenflate` at the level oxipng picks for them, where they used `Libdeflater` before
  (`Deflater::level`, `Deflater::at_level`). Without the feature they choose as before.
- `Options::stop`, a `StopToken` that wraps an `enough::Stop` (enough 0.4.5, MIT OR
  Apache-2.0, which zenflate also uses). Once it says stop, oxipng starts no new trial, as when
  the timeout has passed, and a running `Zenflate` compression stops at its next check. The
  timeout itself still only stops oxipng between trials: the caller puts its own deadline in
  the stop token to stop a running compression. The engine's token stops on a cancel and,
  under a budget, at the budget's end plus the slack a last step may take
  (`Deadline::compression_stop` in `engine/src/budget.rs`).
- `Deadline::new` is unchanged; `Deadline::for_options` also takes the stop token, with the
  feature. `Deflater::deflate_until` takes the deadline, for its stop token.
- `Cargo.toml` and `Cargo.toml.orig`: the `zenflate` feature, and zenflate and enough as
  optional dependencies, each pinned exactly (`=`) with a comment that says why.

`add_icc_profile` still uses `Libdeflater` at level 1: the engine does not call it.

Inflate and CRC-32 (`src/deflate/deflater.rs`) still use libdeflate, with the setting on too,
so the build still needs libdeflate. Moving them to zenflate is deferred to the issue that makes
Pure-Rust PNG compression the default: the engine turns the `zenflate` feature on for every
build, so the change would also replace the inflater that oxipng runs on input with the setting
off.
