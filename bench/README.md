# Benchmark harness

Runs the engine fixtures (`engine/tests/fixtures`) through Scrunch, Competitor A and Competitor B and writes a dated report to `docs/benchmarks/` (Markdown and JSON). The method is in issue #11 and in each report.

```
COMPETITOR_B=/path/to/competitor-b scripts/bench.sh
```

Nothing from Competitor A or Competitor B is in this repository. The harness only runs their command-line tools.

## Install the other apps

Do this outside the repository.

- **Competitor A**: `brew install --cask competitor-a`. The CLI is inside the app bundle: `/Applications/<app>.app/Contents/Helpers/<cli>` (set `COMPETITOR_A` to use another path). It drives the running app. The harness never starts Competitor A and never changes its settings, because a running Competitor A acts on your files: by default it optimises new images on `~/Desktop` and anything you copy. Before you run the benchmark, start Competitor A yourself and, in its settings, turn off the clipboard optimiser and the automatic optimisations (watch paths) for images, videos, audio and PDFs. The harness reads these settings and stops if any is on or Competitor A is not running. Turn them back on afterwards if you use them.
- **Competitor B**: `git clone <competitor B repository URL>`, then `cargo build --release --manifest-path core/Cargo.toml`. The CLI is `core/target/release/competitor-b`; pass it as `COMPETITOR_B`.

When Competitor A or Competitor B is missing or not ready, the run stops before it writes anything. `scripts/bench.sh --allow-missing` writes the report anyway, with that app as "not measured" and the reason.

## What it does

- Copies each fixture into a new temporary folder for every app, setting and run. The originals and the clipboard are never touched.
- Scrunch: calls the engine's `optimize` with each preset, once with the app's 1 s time budget and once with no budget. Not tuned per fixture.
- Competitor A and Competitor B: their CLIs at default settings, at their most aggressive documented setting, and lossless where the CLI offers it.
- Times each command from spawn to exit, 5 runs, median.
- Scores the median-size output against the original with one SSIMULACRA2 implementation (the rust-av `ssimulacra2` crate, not the engine's metric), after decoding with pure-Rust decoders. Outputs in other formats are marked "not scored"; outputs with other dimensions are marked "not comparable".
- Notes when an output drops the original's ICC profile, changes format, or varies in size between runs.
