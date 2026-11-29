# Benchmark: first tier on the screenshot (2026-11-29)

Recorded by hand from the engine benchmark test `first_tier_is_within_150_ms_on_the_screenshot`, not by `scripts/bench.sh`. Scrunch only; no competitor runs.

## Headline

The first tier (#28) is within ADR-0002's 150 ms to the first result. On the 2880 × 1800 screenshot it takes a median of 119 to 131 ms and makes a lossless PNG of 1751 KB (72% of the input). The test fails when the median is over 150 ms.

The first call after start-up took up to 156 ms. The decoder helper stays running between copies, so the test does not count that call.

## Setup

- Mac: Apple M3 Pro, 36 GB RAM, macOS 27.2.1 (26B131)
- Scrunch: engine at commit `fb51ece`, release build, `optimize_fast` called in process, as the decoder helper calls it
- Command: `cargo test --release -p scrunch-engine --test benchmark first_tier -- --ignored --nocapture`

## Method

- One cold call, then 7 timed calls on the same input. Time: wall clock of `optimize_fast`, in memory, with no process start or file I/O. Median and max of the 7 calls.
- The first tier decodes the PNG with the pure-Rust decoder (about 30 ms; oxipng only sees bytes it accepted), then runs one oxipng compression at preset 0 with libdeflate level 3. There is no SSIMULACRA2 search.
- Size: KB = 1000 bytes. Every run gave the same output.

## screenshot.png

2880 × 1800 PNG, 2433.0 KB.

| Run | Output | % of input | Median | Max | Cold |
|---|---:|---:|---:|---:|---:|
| 1 | 1751 KB | 72.0% | 119 ms | 120 ms | 152 ms |
| 2 | 1751 KB | 72.0% | 126 ms | 127 ms | 125 ms |
| 3 | 1751 KB | 72.0% | 131 ms | 146 ms | 156 ms |
| 4 | 1751 KB | 72.0% | 127 ms | 130 ms | 128 ms |
| 5 | 1751 KB | 72.0% | 129 ms | 131 ms | 129 ms |

## Settings not chosen

oxipng without the decode, median of 5 calls, same Mac. Add about 30 ms for the decode.

| oxipng preset | libdeflate level | Output | Time |
|---:|---:|---:|---:|
| 0 | 1 | 1895 KB | 83 ms |
| 0 | 3 (chosen) | 1751 KB | 100 ms |
| 0 | 4 | 1712 KB | 110 ms |
| 2 | 1 | 1841 KB | 116 ms |
| 2 | 2 | 1708 KB | 131 ms |
| 2 | 4 | 1612 KB | 148 ms |

Preset 2 at level 2 or more, with the decode, is at or over 150 ms. Preset 0 at level 4 leaves only about 10 ms of margin.
