# Benchmark: promised formats after review (2026-11-30)

Recorded by hand for #33 from a temporary Swift test, not by `scripts/bench.sh`. Scrunch only; no competitor runs. The test is not committed.

## Headline

- The optimize result now says whether the image has transparent pixels, so the app no longer asks the helper for a separate opacity decode. A PNG copy needs 2 decodes in the helper instead of 3. The removed decode took 9 to 57 ms on the fixtures, before the cost of sending the image over XPC.
- The time from the start of a run to its first clipboard write fell on every fixture: by 53 to 90 ms on the 2880 × 1800 screenshot.
- The lossless PNG of a PNG copy differs from the original on all 11 fixtures, with the same pixels: 8 to 52% smaller on the 10 real images, and 99% smaller on the synthetic `compressible.png`, which has no compression. Scrunch already warms it after the copy when it is 1 MB or less and the metadata policy removes something (the default), so #33 adds no warming.

## Setup

- Mac: Apple M3 Pro, macOS 27.2.1 (26B131). The machine was loaded by other work, so the times are noisy: read them as ranges, not exact values.
- Engine: release build from `scripts/build-engine.sh`, called in process through the tests' `LocalEngine`, with no time budget. The Swift test code is a debug build.
- Before: commit `a8548c5`. After: commit `ec22936`.

## Method

- Opacity decode: the median of 7 calls to the engine's old `is_opaque`, in memory.
- First write: `ClipboardOptimizer.run(quality: .lossless)` with a paste context, on a fake pasteboard that notes the time of the first `replaceImage`. Median of 5 runs. Before, the run asks for the opacity decode between the fast tier and the first write; after, it does not. The after column shows two separate test runs.
- Lossless PNG: one `convert` of each fixture to PNG at Lossless with the default metadata policy, compared with the original by bytes and by decoded pixels.
- Fixtures are in `engine/tests/fixtures/`, except `compressible.png`, which is in `app/Tests/ScrunchCoreTests/Fixtures/`. Size: KB = 1000 bytes.

## Time to the first write

| Fixture | Input | Opacity decode removed | Before | After |
|---|---:|---:|---:|---:|
| screenshot.png | 2433 KB | 38 ms | 247 ms | 157–194 ms |
| photo.png | 5134 KB | 57 ms | 315 ms | 190–257 ms |
| screenshots/code@2x.png | 338 KB | 12 ms | 72 ms | 53–60 ms |
| screenshots/article@2x.png | 273 KB | 9 ms | 86 ms | 52–74 ms |
| mixed/card-over-photo.png | 1023 KB | 11 ms | 68 ms | 55–62 ms |

Some drops are larger than the decode that was removed. That is noise from the loaded machine.

## Lossless PNG of a PNG copy

| Fixture | Original | Lossless PNG | % of original | Same pixels | Time |
|---|---:|---:|---:|---|---:|
| screenshot.png | 2433 KB | 1267 KB | 52% | yes | 3.96 s |
| photo.png | 5134 KB | 4725 KB | 92% | yes | 0.89 s |
| screenshots/code@2x.png | 338 KB | 206 KB | 61% | yes | 0.74 s |
| screenshots/article@2x.png | 273 KB | 130 KB | 48% | yes | 0.56 s |
| mixed/card-over-photo.png | 1023 KB | 789 KB | 77% | yes | 0.28 s |
| screenshots/chart@2x.png | 202 KB | 124 KB | 61% | yes | 0.51 s |
| screenshots/dark@2x.png | 291 KB | 181 KB | 62% | yes | 0.42 s |
| screenshots/settings@2x.png | 192 KB | 125 KB | 65% | yes | 0.38 s |
| mixed/article-with-photo.png | 476 KB | 362 KB | 76% | yes | 0.18 s |
| mixed/photo-viewer.png | 1538 KB | 1216 KB | 79% | yes | 0.19 s |
| compressible.png | 16.5 KB | 0.16 KB | 1% | yes | 0.003 s |

The times have no budget. In the app, the helper stops each conversion after 1 s.

## What this means for warming

- The lossless PNG is a different file from the original, so it must be made; the original cannot stand in for it. When this was measured (#33), `PromisedFormats.prepare()` warmed it for PNG copies of 1 MB or less only when the metadata policy removed something, and a copy with all metadata kept went to lossless targets as the original at once.
- Since #57, `prepare()` warms it for every PNG copy of 1 MB or less. When all metadata is kept, a lossless target gets it if it is ready within the paste wait and smaller than the original, and gets the original otherwise.
- Above 1 MB the lossless PNG is made only when an app asks for it. Most take longer than the 300 ms a paste waits, so such a paste gets the copied type's optimized bytes.
