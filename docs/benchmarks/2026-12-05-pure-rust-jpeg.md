# Benchmark: the pure-Rust JPEG encoder setting (2026-12-05)

The parity bar of #186 for zenjpeg 0.8.4 against jpegli (with mozjpeg as its fallback), from
the [encoder survey](2026-12-05-own-encoders-survey.md) (#179). Scrunch only; no other apps.

- Machine: the rig, AMD Ryzen 5 7600 (6 cores, 12 threads), Linux x86-64, rustc 1.100.0.
  Release profile. The parity benchmark was run on the Mac too ([Apple Silicon](#apple-silicon)).
- Commands:

  ```sh
  cargo test --release -p scrunch-engine --test benchmark pure_rust_jpeg \
    -- --ignored --nocapture
  cargo test --release -p scrunch-engine --test benchmark hdr_jpeg -- --ignored --nocapture
  cargo test --release -p scrunch-engine --lib gain_map_quality -- --ignored --nocapture
  cargo run --release -p scrunch-encoder-survey -- jpeg
  ```

- The parity benchmark runs the engine's own `convert` to JPEG with the setting off and on, on
  the survey's 7 JPEG fixtures, each decoded to a PNG first, as the survey does. One run per
  cell. Scores: SSIMULACRA2 (rust-av) on the output decoded with zune-jpeg.
- Size: KB = 1000 bytes. Time: wall clock, in memory.

## Result

Before the setting is turned on by default: on JPEG input through `optimize` at Balanced, the rig
gave zenjpeg's output 4.4% larger on `photo-12mp.jpg` and about 5% larger on the HDR photo
(2230 KB against 2125 KB); the Mac gave both 0.4% to 0.5% smaller ([HDR](#hdr-171)).

| Bar | zenjpeg, 4:2:0 (the setting) | Verdict |
|---|---|---|
| Total size within 1% of jpegli, Balanced | −1.1% | met |
| Total size within 1% of jpegli, Smallest | +0.3% | met |
| One encode at most 1.5 times jpegli's time | 1.07 to 1.28 times | met |
| HDR gain map tests pass | all three variants pass | met |
| HDR: gain map and rebuild add at most 15% | +1.6% (Balanced), +2.4% (Smallest) | met |

- **Chroma subsampling: 4:2:0 only.** At 4:4:4, zenjpeg misses the bar: 4.0% and 10.3% larger,
  and one encode takes up to 1.73 times jpegli's time. Searching both and keeping the smaller
  output would save 0.6% more at Balanced and nothing at Smallest, for twice the trials. jpegli
  stays as it is. `ZENJPEG_SUBSAMPLING` in `engine/src/jpeg_encode.rs`.
- **Quality range: 30 to 95, as for jpegli.** On the screenshots at Smallest, zenjpeg's output
  scores about 2 above the target, a sign that the search stops at the bottom of the range. A
  lower bottom makes the totals larger, not smaller (see [Quality range](#quality-range)).
- **zenjpeg's SIMD color conversion is on** (its `yuv` feature). The decoder feature is on, for
  the lossless rewrite only (#200): the engine still decodes pixels with zune-jpeg.
- **Cancellation:** zenjpeg has a stop hook (`enough::Stop`, checked per row as the pixels go
  in). A cancel stops a zenjpeg encode at its next check, and no other encoder starts in its
  place. A budget that runs out does not stop the encode; the quality search stops between
  trials, as it does with jpegli.
- **Paste-time conversions (#7):** the 1 s budget and the 300 ms paste wait hold with the
  setting on. See [Paste time](#paste-time-7).
- **JPEG input (`optimize`):** the bar converts PNGs. On the three JPEG fixtures through
  `optimize`, zenjpeg is 4.4% larger at Balanced, all from `photo-12mp.jpg` (2048.9 KB at a
  score of 81.0, against 1944.0 KB at 80.2), and 0.0% at Smallest.

## Paste time (#7)

**The 1 s budget.** `convert` to JPEG with a 1 s budget, median of 3, on the Mac (M3 Pro,
release build, load average 8.2 at the start, 7.2 at the end). `photo-12mp.jpg` is a JPEG, so
`convert` optimizes it.

| Input | Preset | Setting off | Setting on |
|---|---|---:|---:|
| `screenshot.png` | Lossless | 62 ms, 607.9 KB | 68 ms, 608.6 KB |
| `screenshot.png` | Balanced | 769 ms, 366.1 KB | 772 ms, 351.3 KB |
| `screenshot.png` | Smallest | 655 ms, 243.6 KB | 667 ms, 216.2 KB |
| `photo.png` | Lossless | 79 ms, 962.1 KB | 82 ms, 903.6 KB |
| `photo.png` | Balanced | 545 ms, 420.2 KB | 549 ms, 432.3 KB |
| `photo.png` | Smallest | 433 ms, 242.0 KB | 438 ms, 243.0 KB |
| `photo-12mp.jpg` | Lossless | 442 ms, 2367.0 KB | 442 ms, 2367.0 KB |
| `photo-12mp.jpg` | Balanced | 899 ms, 2367.0 KB | 916 ms, 2367.0 KB |
| `photo-12mp.jpg` | Smallest | 848 ms, 1390.8 KB | 878 ms, 1384.5 KB |
| 6K screenshot | Lossless | 270 ms, 1298.5 KB | 271 ms, 1333.4 KB |
| 6K screenshot | Balanced | 738 ms, 1298.5 KB | 726 ms, 1333.4 KB |
| 6K screenshot | Smallest | 713 ms, 633.3 KB | 715 ms, 639.2 KB |

Every conversion ends within the budget with the setting off and on. The timing test
`timing_jpeg_conversions_and_searches_return_within_the_budget_with_zenjpeg`
(`engine/tests/time_budget.rs`) checks the setting-on column.

On the rig, the 6K screenshot with the setting off took 1.85 s at Balanced and Smallest. That is
not a change in behavior: with the setting off, `png_to_jpeg` is the code on `main` (this branch
only passes the encoder through it), and on the Mac the same conversion takes 0.74 s. The
budget does not cap `convert` hard: the quality search stops between trials, and when no trial
passed, `convert` must still return a JPEG, so it makes one more encode at quality 95
(`fallback_speed` in `engine/src/convert.rs`). The step estimates in `engine/src/budget.rs` were
measured on an M3 Pro, so a slower machine can end past the budget. A late conversion does not
hold up a paste (below).

**The 300 ms paste wait.** A paste waits at most `PasteContext.defaultWaitBudget` (300 ms) for a
conversion still being made, then gets nothing for that type, and the pasting app takes another
type from the clipboard. Two tests in `app/Tests/ScrunchCoreTests/PromisedFormatsTests.swift`
paste the JPEG of a PNG screenshot copy (2880 × 1800) right after the copy, through the real
engine, with the setting on and off:

- `aJPEGOfAPNGCopyIsConvertedAndServed` (main run, with a 30 s wait): the JPEG is served with
  either setting.
- `aJPEGPasteRightAfterTheCopyEndsWithinTheDefaultBudget` (`PromisedFormatsTimingTests`): with
  the 300 ms wait, the paste ends within the wait plus 100 ms.

Measured on the Mac (Debug build of the tests, load average 5.7 to 6.0):

| Setting | Paste with the 300 ms wait | Conversions done after the copy |
|---|---:|---:|
| off | 302 ms, nothing (not ready) | 1.36 s |
| on | 302 ms, nothing (not ready) | 1.42 s |

The paste ends at the wait with either setting. The conversions are the JPEG and the PNG at the
preset; both go to the one helper, which answers a connection's requests in turn, so the JPEG is
not ready within 300 ms with either encoder, as before.

## Parity (setting off and on)

### Balanced (target 80)

| Fixture | jpegli (setting off) | zenjpeg (setting on) |
|---|---:|---:|
| `photo.png` | 420.2 KB, 80.4, 1012 ms | 432.3 KB, 80.6, 931 ms |
| `photo-12mp.jpg` | 1943.4 KB, 81.0, 5001 ms | 1935.1 KB, 80.8, 5140 ms |
| `photos/sky.jpg` | 247.8 KB, 81.5, 403 ms | 242.8 KB, 80.4, 420 ms |
| `photos/beach.jpg` | 57.2 KB, 80.4, 255 ms | 56.6 KB, 80.6, 263 ms |
| `mixed/card-over-photo.png` | 136.8 KB, 80.8, 220 ms | 132.0 KB, 80.9, 231 ms |
| `screenshots/code@2x.png` | 184.8 KB, 81.0, 699 ms | 159.0 KB, 80.6, 696 ms |
| `screenshots/article@2x.png` | 138.5 KB, 80.3, 667 ms | 137.9 KB, 80.4, 694 ms |
| **All** | **3128.7 KB, 8260 ms** | **3095.7 KB (−1.1%), 8378 ms (1.01×)** |

### Smallest (target 70)

| Fixture | jpegli (setting off) | zenjpeg (setting on) |
|---|---:|---:|
| `photo.png` | 242.0 KB, 70.2, 651 ms | 243.0 KB, 70.2, 685 ms |
| `photo-12mp.jpg` | 1274.6 KB, 70.1, 4223 ms | 1303.7 KB, 70.7, 4344 ms |
| `photos/sky.jpg` | 146.2 KB, 70.1, 391 ms | 151.6 KB, 70.0, 405 ms |
| `photos/beach.jpg` | 45.5 KB, 70.1, 218 ms | 46.3 KB, 70.7, 220 ms |
| `mixed/card-over-photo.png` | 88.4 KB, 70.7, 179 ms | 80.1 KB, 70.4, 189 ms |
| `screenshots/code@2x.png` | 109.2 KB, 70.3, 582 ms | 92.8 KB, 72.0, 598 ms |
| `screenshots/article@2x.png` | 90.6 KB, 70.2, 559 ms | 85.6 KB, 72.2, 589 ms |
| **All** | **1996.5 KB, 6806 ms** | **2003.1 KB (+0.3%), 7033 ms (1.03×)** |

### One encode at quality 95 (median of 3)

`convert` at Lossless: one encode at the top of the range. Both columns include the same PNG
decode.

| Fixture | jpegli | zenjpeg | Ratio |
|---|---:|---:|---:|
| `photo.png` | 67 ms | 72 ms | 1.07× |
| `photo-12mp.jpg` | 198 ms | 238 ms | 1.20× |
| `photos/sky.jpg` | 30 ms | 35 ms | 1.15× |
| `photos/beach.jpg` | 11 ms | 14 ms | 1.23× |
| `mixed/card-over-photo.png` | 16 ms | 18 ms | 1.16× |
| `screenshots/code@2x.png` | 22 ms | 28 ms | 1.27× |
| `screenshots/article@2x.png` | 20 ms | 26 ms | 1.28× |

## Chroma subsampling

Totals against jpegli, same harness. "Both" is the smaller of the 4:2:0 and 4:4:4 outputs per
fixture, from the two runs.

| zenjpeg | Balanced | Smallest | Slowest one encode |
|---|---:|---:|---:|
| 4:4:4 | +4.0% | +10.3% | 1.73× |
| 4:2:0 | −1.1% | +0.3% | 1.28× |
| Both | −1.7% | +0.3% | two searches |

Without the `yuv` feature, 4:4:4 was +3.9% and +10.3%, with one encode up to 1.72 times jpegli's
time. 4:2:0 was measured with the feature only.

## Quality range

zenjpeg at 4:2:0, with the bottom of the search range lowered for zenjpeg only.

| Bottom | Balanced | Smallest | `code@2x` at Smallest | `article@2x` at Smallest |
|---:|---:|---:|---:|---:|
| 30 | −1.1% | +0.3% | 92.8 KB, 72.0 | 85.6 KB, 72.2 |
| 20 | +1.4% | +1.8% | 84.3 KB, 70.8 | 81.6 KB, 71.4 |
| 10 | +0.4% | +0.4% | 87.5 KB, 71.0 | 83.4 KB, 71.0 |

The screenshots get smaller, but the search bisects a wider range, so on the photos it stops at
a higher quality than with 30. The range stays 30 to 95.

## HDR (#171)

The 12 MP photo as an Ultra HDR file, `optimize`, median of 3, no budget. On the rig, before the
benchmark covered the other two layouts ([Each gain map layout](#each-gain-map-layout-mac)).

| Input | Encoder | Preset | Input size | Output | Score | Time |
|---|---|---|---:|---:|---:|---:|
| photo-12mp.jpg | jpegli | Balanced | 2519 KB | 1943 KB | 80.2 | 5877 ms |
| as Ultra HDR | jpegli | Balanced | 2792 KB | 2125 KB | 80.2 | 5876 ms |
| photo-12mp.jpg | jpegli | Smallest | 2519 KB | 1348 KB | 71.0 | 4920 ms |
| as Ultra HDR | jpegli | Smallest | 2792 KB | 1529 KB | 71.0 | 5001 ms |
| photo-12mp.jpg | zenjpeg | Balanced | 2519 KB | 2048 KB | 81.0 | 5973 ms |
| as Ultra HDR | zenjpeg | Balanced | 2792 KB | 2230 KB | 81.0 | 6070 ms |
| photo-12mp.jpg | zenjpeg | Smallest | 2519 KB | 1341 KB | 71.2 | 5041 ms |
| as Ultra HDR | zenjpeg | Smallest | 2792 KB | 1523 KB | 71.2 | 5160 ms |

The #171 tests (`engine/tests/hdr_cases/`) run twice: `hdr.rs` with the setting off and
`hdr_zenjpeg.rs` with it on. ISO 21496-1, Ultra HDR and Apple gain maps all rebuild and pass.

### Each gain map layout (Mac)

The same benchmark with the photo in all three layouts of #171 (`hdr_photos_12mp` in
`engine/tests/benchmark.rs`): the same primary, metadata and gain map; Ultra HDR has the container
XMP, ISO 21496-1 the version segment on the primary and the parameters on the gain map, Apple the
XMP in Apple's namespace on the gain map. Mac (M3 Pro), median of 3, no budget, load average 3.2
at the start and at the end (5.8 at most over 5 minutes). "Added" is the time against the plain
photo; the budget allows 15%.

| Input | Encoder | Preset | Input size | Output | Score | Time | Added |
|---|---|---|---:|---:|---:|---:|---:|
| photo-12mp.jpg | jpegli | Balanced | 2519 KB | 1944 KB | 80.2 | 2670 ms | |
| as Ultra HDR | jpegli | Balanced | 2792 KB | 2125 KB | 80.2 | 2737 ms | +2.5% |
| as ISO 21496-1 | jpegli | Balanced | 2791 KB | 2124 KB | 80.2 | 2739 ms | +2.6% |
| as Apple | jpegli | Balanced | 2792 KB | 2124 KB | 80.2 | 2743 ms | +2.7% |
| photo-12mp.jpg | jpegli | Smallest | 2519 KB | 1348 KB | 71.1 | 2299 ms | |
| as Ultra HDR | jpegli | Smallest | 2792 KB | 1529 KB | 71.1 | 2365 ms | +2.9% |
| as ISO 21496-1 | jpegli | Smallest | 2791 KB | 1528 KB | 71.1 | 2351 ms | +2.3% |
| as Apple | jpegli | Smallest | 2792 KB | 1529 KB | 71.1 | 2354 ms | +2.4% |
| photo-12mp.jpg | zenjpeg | Balanced | 2519 KB | 1935 KB | 80.1 | 2708 ms | |
| as Ultra HDR | zenjpeg | Balanced | 2792 KB | 2117 KB | 80.1 | 2772 ms | +2.4% |
| as ISO 21496-1 | zenjpeg | Balanced | 2791 KB | 2116 KB | 80.1 | 2782 ms | +2.7% |
| as Apple | zenjpeg | Balanced | 2792 KB | 2116 KB | 80.1 | 2764 ms | +2.1% |
| photo-12mp.jpg | zenjpeg | Smallest | 2519 KB | 1304 KB | 70.0 | 2290 ms | |
| as Ultra HDR | zenjpeg | Smallest | 2792 KB | 1485 KB | 70.0 | 2357 ms | +2.9% |
| as ISO 21496-1 | zenjpeg | Smallest | 2791 KB | 1484 KB | 70.0 | 2361 ms | +3.1% |
| as Apple | zenjpeg | Smallest | 2792 KB | 1484 KB | 70.0 | 2367 ms | +3.4% |

The three layouts give the same sizes to within 1 KB: the work is the same two encodes and the
rebuild, and only the metadata differs. On the Mac, zenjpeg's search on `photo-12mp.jpg` at
Balanced stops at another quality than on the rig: 1935 KB at 80.1, against 2048 KB at 81.0 there
(SIMD paths differ between x86-64 and arm64; see [Apple Silicon](#apple-silicon)).

### Gain map quality

`GAIN_MAP_QUALITY` stays 85. Gain maps made from the photo fixtures and stored at 95 by jpegli,
re-encoded once by each encoder:

| Fixture | Gain map | jpegli at 85 | zenjpeg at 85 | zenjpeg at 80 |
|---|---|---:|---:|---:|
| `photo-12mp.jpg` | 1008×756, 288.6 KB | 176.8 KB, 81.8 | 189.5 KB, 86.4 | 164.4 KB, 82.8 |
| `photos/sky.jpg` | 400×266, 18.6 KB | 9.6 KB, 85.0 | 9.2 KB, 86.9 | 7.4 KB, 83.1 |
| `photos/beach.jpg` | 320×240, 18.3 KB | 9.9 KB, 86.8 | 9.2 KB, 89.2 | 7.8 KB, 87.0 |

At 85, zenjpeg scores 1.9 to 4.6 higher than jpegli, so 85 stays. At 80, zenjpeg is 7% to 23%
smaller than jpegli at 85 and scores higher on two of the three (82.8 against 81.8, 87.0 against
86.8), lower on `sky` (83.1 against 85.0). A quality per encoder is left for the issue that turns
the setting on by default.

## Lossless rewrite (#30)

**Yes, with one change in the engine.** zenjpeg 0.8.4 has what the lossless rewrite needs, so it
can replace mozjpeg there. That is a separate issue; the rewrite stays on mozjpeg here.

What #30 does (`transcode` in `engine/src/jpeg_encode.rs`, `scrunch_mozjpeg_transcode` in
`engine/csrc/mozjpeg_shim.c`): read the DCT coefficients (`jpeg_read_coefficients`), write them
again as progressive scans (`jpeg_simple_progression`) with optimized Huffman tables
(`optimize_coding`), with the APPn and COM segments the caller gives. Where zenjpeg has each
part (paths in the crate, `zenjpeg-0.8.4/src/`):

| #30 needs | zenjpeg 0.8.4 | Where |
|---|---|---|
| Read the coefficients, without decoding pixels | `Decoder::decode_coefficients_with_extras` | `decode/mod.rs` |
| Write them unchanged | `lossless::restructure`: "without touching coefficient values" | `lossless/restructure.rs` |
| Progressive scans | `OutputMode::Progressive`: a fixed jpegli-style scan script | `lossless/restructure.rs` |
| Optimized Huffman tables | Built from the tokenized scans (`generate_optimized_tables`) | `lossless/restructure.rs`, `huffman/optimize` |
| Gray, YCbCr, CMYK and YCCK input | 1, 3 and 4 components; Adobe APP14 kept (gray and CMYK measured) | `decode/parser/` |
| Progressive input | Decoded (measured) | `decode/parser/scan.rs` |
| Cancel | Takes an `enough::Stop`, checked between steps | `lossless/restructure.rs` |
| Copy the segments the caller gives | No: keeps every segment of the input (`PreserveConfig::all()`) | `lossless/restructure.rs` |

The one gap is the segments. `restructure` writes the input's own APPn and COM segments, and takes
no list. #30 passes the list that the Metadata policy keeps, and for an HDR JPEG's primary image
its own Multi-Picture Format index (#171). The engine can take them out after SOI and put its own
in, as `with_segments` in `engine/src/jpeg_encode.rs` does for zenjpeg's encoder now. The module
needs zenjpeg's `decoder` feature, which adds no crate (`Cargo.lock` did not change).

Measured on the Mac with a temporary test (not committed): `restructure` with
`OutputMode::Progressive` against `transcode`, with the segments of the input. Release build,
load average 7.0. "Same pixels" compares zenjpeg's output with the input, both decoded with
zune-jpeg.

| Input | Input size | mozjpeg rewrite | zenjpeg | Change | Same pixels | mozjpeg | zenjpeg |
|---|---:|---:|---:|---:|---|---:|---:|
| `photo-12mp.jpg` | 2519.4 KB | 2375.9 KB | 2351.9 KB | −1.0% | yes | 398 ms | 134 ms |
| `photos/sky.jpg` | 520.9 KB | 481.2 KB | 480.8 KB | −0.1% | yes | 77 ms | 24 ms |
| `photos/beach.jpg` | 74.5 KB | 70.9 KB | 67.9 KB | −4.3% | yes | 25 ms | 7 ms |
| `cmyk.jpg` | 4.1 KB | 3.7 KB | 3.4 KB | −8.6% | yes | 0 ms | 0 ms |
| Gray (jpegli, quality 92, 12 MP) | 2979.8 KB | 2960.6 KB | 2993.3 KB | +1.1% | yes | 520 ms | 145 ms |
| `sky.jpg` rewritten by mozjpeg (progressive) | 477.2 KB | 477.2 KB | 476.9 KB | −0.1% | yes | 86 ms | 27 ms |

zenjpeg is smaller on 5 of the 6 and about 3 times as fast. On the gray image it is 1.1% larger,
and larger than the input, so the engine would keep the input. The separate issue should measure
gray images more, and keep mozjpeg's output there if the gap holds.

Proposed issue: "Rewrite JPEGs losslessly with zenjpeg instead of mozjpeg". With the Pure-Rust
JPEG encoder setting on, `transcode` (#30) uses `zenjpeg::lossless::restructure` with
`OutputMode::Progressive` in place of `scrunch_mozjpeg_transcode`, then replaces the output's
APPn and COM segments with the list it was given (the Metadata policy's, and an HDR primary's
own index, #171). Turn on zenjpeg's `decoder` feature. Tests: the rewrite keeps the pixels
(coefficients) of every JPEG fixture, gray, CMYK and progressive input included; the Metadata
policy gives the same segments with either library; a cancel stops a rewrite. Benchmark against
mozjpeg on the JPEG fixtures and on gray images, where zenjpeg was 1.1% larger. Out of scope:
removing `mozjpeg-sys`, which jpegli's fallback encode still uses.

### zenjpeg rewrite in the engine (#200)

With the setting on, `transcode` now rewrites with zenjpeg. Two findings changed the plan above:

- **Padding blocks.** zenjpeg 0.8.4 writes every block it stores into a progressive scan of one
  component, the blocks that pad the last MCU row or column included. A decoder reads only the
  blocks that the component's size covers. `mixed/photo-caption.jpg` (1200 × 900, 4:2:0) has a
  row of such blocks: libjpeg decodes zenjpeg's output to the same pixels, but zune-jpeg, the
  engine's decoder, refuses it. The engine checks the component sizes after a strict read of
  the coefficients and rewrites such input with mozjpeg.
- **Truncated input.** `restructure` reads with libjpeg's tolerance and fills a truncated scan
  with zeros. The strict read refuses such input, as the mozjpeg shim does on a warning.

The segments: the engine takes out the APPn and COM segments that `restructure` copies, and
writes the JFIF or Adobe segment that mozjpeg writes for the input, then the given ones. The
output has the same segments as mozjpeg's, on every input below.

Measured on the rig with
`cargo test --release -p scrunch-engine --lib lossless_rewrite_benchmark -- --ignored --nocapture`:
`transcode` with each library, no segments given, median of 3. Load average 11.6 at the start,
19.6 at the end, so the times are high on both sides; the ratios compare runs side by side.
"Writer" is the library that wrote zenjpeg's column. The gray inputs are the photos' luma, encoded
by jpegli.

| Input | Input size | mozjpeg | zenjpeg | Change | Writer | mozjpeg | zenjpeg |
|---|---:|---:|---:|---:|---|---:|---:|
| `photo-12mp.jpg` | 2519.4 KB | 2366.4 KB | 2342.5 KB | −1.0% | zenjpeg | 1118 ms | 285 ms |
| `photos/sky.jpg` | 520.9 KB | 477.2 KB | 476.9 KB | −0.1% | zenjpeg | 200 ms | 40 ms |
| `photos/beach.jpg` | 74.5 KB | 70.9 KB | 67.9 KB | −4.3% | zenjpeg | 68 ms | 15 ms |
| `mixed/photo-caption.jpg` | 535.7 KB | 471.3 KB | 471.3 KB | 0.0% | mozjpeg | 171 ms | 177 ms |
| `cmyk.jpg` | 4.1 KB | 3.6 KB | 3.3 KB | −9.4% | zenjpeg | 0 ms | 0 ms |
| Gray pattern, 512 × 512, quality 92 | 113.7 KB | 112.4 KB | 113.6 KB | +1.1% | zenjpeg | 22 ms | 6 ms |
| `sky.jpg` rewritten by mozjpeg (progressive) | 477.2 KB | 477.2 KB | 476.9 KB | −0.1% | zenjpeg | 211 ms | 48 ms |
| `photo-12mp.jpg` gray, quality 92 | 2979.8 KB | 2960.6 KB | 2993.3 KB | +1.1% | zenjpeg | 1333 ms | 281 ms |
| `photo-12mp.jpg` gray, quality 75 | 1772.8 KB | 1765.8 KB | 1775.6 KB | +0.6% | zenjpeg | 1072 ms | 227 ms |
| `photos/sky.jpg` gray, quality 92 | 341.7 KB | 341.7 KB | 341.7 KB | −0.0% | zenjpeg | 157 ms | 33 ms |
| `photos/sky.jpg` gray, quality 75 | 176.6 KB | 176.9 KB | 176.7 KB | −0.1% | zenjpeg | 110 ms | 22 ms |
| `photos/beach.jpg` gray, quality 92 | 93.9 KB | 93.2 KB | 95.0 KB | +1.9% | zenjpeg | 56 ms | 12 ms |
| `photos/beach.jpg` gray, quality 75 | 69.3 KB | 70.0 KB | 69.3 KB | −0.9% | zenjpeg | 57 ms | 11 ms |

On the color inputs that zenjpeg writes it is smaller, and 3.9 to 5 times as fast; the strict
read is included in its time. On gray input it is larger on 4 of the 7, by up to 1.9%; on 3 of
them its output is not smaller than the input, so the engine keeps the input where mozjpeg saved
0.4% to 0.7%. The gap on gray images holds. Rewriting gray input with mozjpeg, or keeping the
smaller of the two, is left for a later issue.

## Apple Silicon

The parity benchmark (the first command above) on the Mac, on the branch with the app wiring:

- Machine: Apple M3 Pro (12 cores), macOS 27.2.1 (arm64), rustc 1.100.0, release profile.
- Other work ran on the machine at the same time (load average 13.3 at the start, 11.5 at the
  end), so the times are high on both sides; the ratios compare runs made side by side.

The bar holds: total size −1.3% at Balanced and +0.3% at Smallest, one encode at most 1.11 times
jpegli's time.

| Bar | zenjpeg, 4:2:0 (the setting) | Verdict |
|---|---|---|
| Total size within 1% of jpegli, Balanced | −1.3% (3089.2 against 3128.8 KB) | met |
| Total size within 1% of jpegli, Smallest | +0.3% (2003.0 against 1996.5 KB) | met |
| One encode at most 1.5 times jpegli's time | 1.01 to 1.11 times | met |
| Search time, all 7 fixtures | 0.98 times (Balanced), 0.98 times (Smallest) | |

**Sizes against the rig.** The note gives sizes to 0.1 KB, so a byte-for-byte check is not
possible from it. At that precision, 23 of the 28 size cells are the same. The others:

| Preset | Fixture | Encoder | Rig | Mac |
|---|---|---|---:|---:|
| Balanced | `photo-12mp.jpg` | jpegli | 1943.4 KB, 81.0 | 1943.5 KB, 81.0 |
| Balanced | `photo-12mp.jpg` | zenjpeg | 1935.1 KB, 80.8 | 1935.2 KB, 80.8 |
| Balanced | `screenshots/code@2x.png` | zenjpeg | 159.0 KB, 80.6 | 152.5 KB, 80.2 |
| Balanced | `screenshots/article@2x.png` | zenjpeg | 137.9 KB, 80.4 | 137.8 KB, 80.3 |
| Smallest | `photo-12mp.jpg` | zenjpeg | 1303.7 KB, 70.7 | 1303.6 KB, 70.7 |

Both encoders use SIMD paths that differ between x86-64 and arm64, so their output differs a
little. On `code@2x` at Balanced the zenjpeg search stops at another quality: 4% smaller, still
above the target. `photos/beach.jpg` at Smallest has the same size on both and scores 70.6 here
against 70.7.

One encode at quality 95 (median of 3):

| Fixture | jpegli | zenjpeg | Ratio |
|---|---:|---:|---:|
| `photo.png` | 78 ms | 82 ms | 1.05× |
| `photo-12mp.jpg` | 248 ms | 275 ms | 1.11× |
| `photos/sky.jpg` | 38 ms | 39 ms | 1.04× |
| `photos/beach.jpg` | 16 ms | 17 ms | 1.05× |
| `mixed/card-over-photo.png` | 20 ms | 21 ms | 1.07× |
| `screenshots/code@2x.png` | 32 ms | 32 ms | 1.01× |
| `screenshots/article@2x.png` | 27 ms | 28 ms | 1.03× |

## Survey harness

`cargo run --release -p scrunch-encoder-survey -- jpeg` now has a "zenjpeg (engine setting)"
column: the engine's `convert` with the setting on. Totals against jpegli:

| Column | Balanced | Smallest |
|---|---:|---:|
| zenjpeg (engine setting, 4:2:0) | 3095.7 KB (−1%) | 2003.1 KB (+0%) |
| zenjpeg (survey: 4:2:0 and 4:4:4, smaller kept) | 3049.4 KB (−3%) | 2012.0 KB (+1%) |

One encode at quality 95 (median of 3), the engine's `convert` at Lossless for both:

| Fixture | jpegli | zenjpeg (engine setting) | Ratio |
|---|---:|---:|---:|
| `photo.png` | 58 ms | 64 ms | 1.10× |
| `photo-12mp.jpg` | 212 ms | 253 ms | 1.19× |
| `screenshots/code@2x.png` | 22 ms | 28 ms | 1.27× |

The survey's own zenjpeg column times the encoder alone (46 ms at 4:2:0 on `photo.png`), without
the PNG decode that `convert` adds, so it is not comparable with the engine columns.
