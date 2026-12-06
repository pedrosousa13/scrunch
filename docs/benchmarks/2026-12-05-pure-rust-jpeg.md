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
- **zenjpeg's SIMD color conversion is on** (its `yuv` feature). The decoder feature is off: the
  engine only encodes with zenjpeg.
- **Cancellation:** zenjpeg has a stop hook (`enough::Stop`, checked per row as the pixels go
  in). A cancel stops a zenjpeg encode at its next check, and no other encoder starts in its
  place. A budget that runs out does not stop the encode; the quality search stops between
  trials, as it does with jpegli.
- **Paste-time budget:** with the setting on, conversions to JPEG under the 1 s budget stay
  within it on `screenshot.png`, `photo.png`, `photo-12mp.jpg` and a 6K screenshot. With the
  setting off, the 6K screenshot took 1.85 s at Balanced and Smallest on the rig; that is the
  same code as before this change.
- **JPEG input (`optimize`):** the bar converts PNGs. On the three JPEG fixtures through
  `optimize`, zenjpeg is 4.4% larger at Balanced, all from `photo-12mp.jpg` (2048.9 KB at a
  score of 81.0, against 1944.0 KB at 80.2), and 0.0% at Smallest.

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

The 12 MP photo as an Ultra HDR file, `optimize`, median of 3, no budget.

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
