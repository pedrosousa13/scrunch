# Benchmark: conversions shared by a run's two writes (2026-12-01)

Recorded by hand for #5 from a temporary Swift test, not by `scripts/bench.sh`. Scrunch only; no competitor runs. The test is not committed.

## Headline

- A copy now makes half as many conversions in the decoder helper when both tiers write the clipboard: 1 instead of 2 for copies over 1 MB, and 2 instead of 4 for copies of 1 MB or less, which also warm their lossless PNG. The final write uses the conversions that the fast tier started, finished or still running.
- The time from the start of a run to its first clipboard write did not change. The code on that path is the same, and the after medians are within the spread of the two before runs, or a few milliseconds below it. The machine was very loaded, so read the times as ranges.
- The whole measurement, 49 runs with every conversion awaited, took 208 to 212 s before and 120 s after.

## Setup

- Mac: Apple M3 Pro, macOS 27.2.1 (26B131). Other work kept the 1-minute load average between 36 and 85 during the runs, so the times are noisy.
- Engine: release build from `scripts/build-engine.sh`, called in process through the tests' `LocalEngine`, with no time budget. The Swift test code is a debug build.
- Before: `origin/main` at `5a04f01`, measured twice. After: commit `7b842b6`, measured once.

## Method

- Each run: `ClipboardOptimizer.run(quality: .balanced)` with a paste context for an unknown app, the default metadata policy, a `TestClock` so the final search always runs, and a fake pasteboard. Both tiers wrote the clipboard in every run.
- Conversions: an engine wrapper counts each `convert` call. The run's promised formats are awaited with `prepared()` before the count is read, so every conversion either write started is counted.
- First write: time from just before `run` to the first `replaceImage` call, after the first write's warming has started. Median of 7 runs per fixture.
- Fixtures are in `engine/tests/fixtures/`. Size: KB = 1000 bytes.

## Results

| Fixture | Input | Conversions before | Conversions after | First write before | First write after |
|---|---:|---:|---:|---:|---:|
| screenshot.png | 2433 KB | 2 | 1 | 154–163 ms | 141 ms |
| photo.png | 5134 KB | 2 | 1 | 194–224 ms | 180 ms |
| screenshots/code@2x.png | 338 KB | 4 | 2 | 51–60 ms | 45 ms |
| screenshots/article@2x.png | 273 KB | 4 | 2 | 43–55 ms | 42 ms |
| mixed/card-over-photo.png | 1023 KB | 2 | 1 | 41–61 ms | 38 ms |
| photo-12mp.jpg | 2519 KB | 2 | 1 | 10–11 ms | 8 ms |
| mixed/photo-caption.jpg | 536 KB | 4 | 2 | 2 ms | 2 ms |

The before ranges are the medians of the two before runs. The conversions per write are the other format at the preset (a JPEG for a PNG copy, a PNG for a JPEG copy), plus the lossless PNG when the copy is 1 MB or less (`PromisedFormats.losslessWarmLimit`). The copied type at the preset is each write's own optimized bytes, so it is never converted.

## What this means

- The helper has half the work after each copy, so pastes of the other format and other copies' requests wait less for it.
- The first write starts the same conversions as before and does not wait for them, so the 150 ms first-result budget (ADR 0002) does not change. The after times are a little lower on most fixtures, but the before runs alone vary by up to 30 ms, so this is noise.
