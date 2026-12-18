# Benchmark harness

Runs the engine fixtures (`engine/tests/fixtures`) through Scrunch and two competitors, competitor A
and competitor B, and writes a dated report to `docs/benchmarks/` (Markdown and JSON). The method is
in issue #11 and in each report.

```
scripts/bench.sh
scripts/bench.sh --help
```

Nothing from the competitors is in this repository, not even their names (#89). The harness only
runs their command-line tools, from the paths you give it.

## Set up the competitors

Do this outside the repository. The maintainer keeps which app is competitor A and which is
competitor B, and where to get them, outside the repository.

- **Competitor A** is a macOS app with a CLI inside its app bundle, in `Contents/Helpers/`. Set
  `COMPETITOR_A` to that CLI's path. The CLI drives the running app. The harness never starts
  competitor A and never changes its settings, because the running app acts on your files: by
  default it optimises new images on `~/Desktop` and anything you copy. Before you run the
  benchmark, start the app yourself and, in its settings, turn off the clipboard optimiser and the
  automatic optimisations (watch paths) for images, videos, audio and PDFs. The harness reads these
  settings and stops if any is on or the app is not running. Turn them back on afterwards if you use
  them.
- **Competitor B** is a CLI built from source: clone its repository, then `cargo build --release
  --manifest-path core/Cargo.toml`. The CLI is `core/target/release/<name>`. Set `COMPETITOR_B` to
  its path. `scripts/bench.sh` records the clone's commit in the report.

Set the two variables in the environment, or put them in `bench/competitors.env`. `scripts/bench.sh`
reads that file when it exists; it sets only the variables that the environment does not set, so a
value in the environment wins. Git ignores the file, so the real paths stay on your Mac:

```
COMPETITOR_A=/Applications/<app>.app/Contents/Helpers/<cli>
COMPETITOR_B=/path/to/clone/core/target/release/<cli>
```

When a competitor is missing or not ready, the run stops before it writes anything.
`scripts/bench.sh --allow-missing` writes the report anyway, with that app as "not measured" and the
reason.

## What it does

- Copies each fixture into a new temporary folder for every app, setting and run. The originals and the clipboard are never touched.
- Scrunch: calls the engine's `optimize` with each preset, once with no time budget and once
  with a 1 s budget. The no-budget run is the app default: since #172 the app's own shrinks
  have no budget. The 1 s budget is the one the app gives a paste target's format conversion
  (#7, `DecoderHelper.optimizerBudget`). Not tuned per fixture.
- Competitors A and B: their CLIs at default settings, at their most aggressive documented setting,
  and lossless where the CLI offers it.
- Times each command from spawn to exit, 5 runs, median.
- Scores the median-size output against the original with one SSIMULACRA2 implementation (the rust-av `ssimulacra2` crate, not the engine's metric), after decoding with pure-Rust decoders. Outputs in other formats are marked "not scored"; outputs with other dimensions are marked "not comparable".
- Notes when an output drops the original's ICC profile, changes format, or varies in size between runs.
- Writes the competitors as "Competitor A" and "Competitor B", their commands as `competitor-a` and
  `competitor-b`, and their JSON keys as `competitor-a` and `competitor-b`. A competitor's own
  output, such as an error message, is copied as it is: before you commit a report, the local
  competitor-name check must pass. It is untracked and gitignored, at
  `scripts/local/check-competitor-names.sh`; run it when that file exists
  (docs/agents/loop-environment.md, "Competitor names").

## Run on Linux

The harness and the engine also build and run on Linux (#215). Competitor A is a macOS app, so it
is always "not measured" there.

1. Install a C and C++ compiler, CMake and nasm (on Ubuntu: `sudo apt install build-essential
   cmake nasm`), and Rust (rustup).
2. Fetch the engine's C++ sources, which are git submodules:
   `git submodule update --init --depth 1`. Without them the engine build stops and prints this
   command.
3. Build competitor B as above, if you measure it, and set `COMPETITOR_B`.
4. Run `scripts/bench.sh --allow-missing`. It builds under `~/Library/Developer/Xcode/DerivedData`
   unless you set `SCRUNCH_BUILD_ROOT` (see `scripts/build-dir.sh`).

On Linux the engine links libstdc++, and the report's machine fields come from `/proc/cpuinfo`,
`/proc/meminfo`, `/etc/os-release` and `uname -r`. The Setup line then says "Machine" in place of
"Mac", with the CPU, its cores and threads, the RAM, the distribution and the kernel.

The engine's tests run with `cargo test --locked -p scrunch-engine`. The tests that decode WebP and
AVIF output call macOS `sips` (`engine/tests/common/mod.rs`), so on Linux they fail with "No such
file or directory": run those on a Mac.
