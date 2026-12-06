# Benchmark: the pure-Rust WebP encoder setting (2026-12-05)

The parity bar of #185 for zenwebp 0.4.6 against libwebp 1.6.0, from the
[encoder survey](2026-12-05-own-encoders-survey.md) (#179). Scrunch only; no other apps.

- Machine: the rig, AMD Ryzen 5 7600 (6 cores, 12 threads), Linux x86-64, rustc 1.100.0.
  Release profile (`cargo test --release`). Apple Silicon numbers are in
  [their own section](#apple-silicon).
- Commands:

  ```sh
  cargo test --release -p scrunch-engine --test benchmark pure_rust_webp_lossy \
    -- --ignored --nocapture
  cargo test --release -p scrunch-engine --test benchmark pure_rust_webp_lossless \
    -- --ignored --nocapture
  ```

- The survey harness (`bench/survey`) is not on `main`, so these benchmarks are in
  `engine/tests/benchmark.rs`. The lossy one runs the engine's own `convert`, not the survey's
  search, so its sizes differ a little from the survey's.
- Size: KB = 1000 bytes. Time: wall clock, in memory.

## Result

| Mode | Bar | zenwebp | Verdict |
|---|---|---|---|
| Lossy, Balanced | size ≤ libwebp m2, time ≤ 1.5× | +0.9%, ≤ 1.13× (method 1, M3 Pro) | misses size by 0.9% |
| Lossy, Smallest | size ≤ libwebp m2, time ≤ 1.5× | +3.7%, ≤ 1.13× (method 1, M3 Pro) | misses size by 3.7% |
| Lossless | size ≤ libwebp level 6, each encode ≤ 2× | no setting meets both | misses |

- **Lossy: the setting uses zenwebp at method 1, which misses the size bar.** Method 2 met the
  size bar (3.0% and 2.4% smaller) at 1.32 to 1.33 times libwebp's time on the rig, but on
  Apple Silicon it took up to 1.65 times libwebp's time, over the 1.5 times bar. No zenwebp
  setting meets both bars on Apple Silicon (see [the method choice](#method-choice-apple-silicon)).
  The maintainer chose speed (2026-12-05): of the settings at most 1.5 times libwebp's time in
  every round, method 1 gives the smallest files. It is 0.9% larger than libwebp at Balanced and
  3.7% larger at Smallest, at 1.09 to 1.13 times its time. `ZENWEBP_LOSSY_METHOD` in
  `engine/src/webp.rs`. Lossy WebP still uses zenwebp with the setting on, because the setting
  is off by default and a later issue decides the default.
- **Lossless misses the bar, so it stays on libwebp even with the setting on.** The closest
  settings: method 4 at effort 75 is 0.4% larger and its slowest encode takes 2.2 times
  libwebp's time; method 4 at effort 100 is 3.0% smaller but up to 3.9 times slower. Method 6,
  the survey's, is 12.8% smaller but up to 38 times slower.
- Cancellation: zenwebp has a stop hook (`enough::Stop`, checked per macroblock row). A cancel
  stops a lossy encode at its next check. A budget that runs out does not stop the encode; the
  quality search stops between trials, as it does with libwebp.
- Paste-time budget: with the setting on, WebP conversions under the 1 s budget stay within it
  (see [Paste-time budget](#paste-time-budget-setting-on)).

## Lossy

`convert` to WebP, no time budget, one run per cell; libwebp (setting off) and zenwebp
(setting on) one after the other per fixture. Cells: size, SSIMULACRA2 (rust-av, on the output
decoded with image-webp), time of the whole conversion. Two runs gave the same sizes and times
within 1%. `mixed/card-over-photo.png` is a graphic to the engine, so `convert` writes it as
lossless WebP with libwebp either way; without it, zenwebp is 3.5% and 3.0% smaller at 1.32
and 1.34 times the time.

### Balanced (target 80)

| Fixture | libwebp m2 (off) | zenwebp m2 (on) |
|---|---:|---:|
| `photo.png` | 551.4 KB, 81.5, 1571 ms | 490.2 KB, 80.4, 1997 ms |
| `photo-12mp.jpg` | 2524.6 KB, 81.0, 7077 ms | 2502.8 KB, 82.0, 9393 ms |
| `photos/sky.jpg` | 329.7 KB, 81.3, 818 ms | 290.5 KB, 80.8, 1122 ms |
| `photos/beach.jpg` | 89.8 KB, 80.7, 417 ms | 88.9 KB, 82.0, 595 ms |
| `mixed/card-over-photo.png` | 598.5 KB, 100.0, 138 ms | 598.5 KB, 100.0, 139 ms |
| **All** | **4094.1 KB, 10023 ms** | **3970.9 KB (−3.0%), 13249 ms (1.32×)** |

### Smallest (target 70)

| Fixture | libwebp m2 (off) | zenwebp m2 (on) |
|---|---:|---:|
| `photo.png` | 288.7 KB, 70.7, 1404 ms | 277.8 KB, 70.1, 1917 ms |
| `photo-12mp.jpg` | 1658.0 KB, 70.9, 6928 ms | 1616.8 KB, 71.2, 9136 ms |
| `photos/sky.jpg` | 186.1 KB, 71.4, 794 ms | 172.0 KB, 70.9, 1079 ms |
| `photos/beach.jpg` | 54.6 KB, 70.9, 413 ms | 54.9 KB, 72.0, 591 ms |
| `mixed/card-over-photo.png` | 598.5 KB, 100.0, 137 ms | 598.5 KB, 100.0, 137 ms |
| **All** | **2786.0 KB, 9678 ms** | **2720.1 KB (−2.4%), 12863 ms (1.33×)** |

### zenwebp by method (totals, rig)

The tables above are at method 2, the first choice. Each method was measured by changing
`ZENWEBP_LOSSY_METHOD`. The machine was under load from other jobs during the method 0 and 1
runs, so compare their times within a row only.

| Method | Balanced | Smallest |
|---|---|---|
| 0 | +0.9%, 1.13× | +3.7%, 1.04× |
| 1 | +0.9%, 1.14× | +3.7%, 1.06× |
| **2** | **−3.0%, 1.32×** | **−2.4%, 1.33×** |
| 3 | −3.8%, 1.43× | −2.4%, 1.43× |
| 4 | −3.8%, 1.43× | −2.6%, 1.46× |

## Lossless

One encode, median of 3, of the 12 lossless fixtures, decoded to RGBA first. libwebp at level 6
with exact colors, as the engine encodes; zenwebp with exact colors at a method (`m`) and an
effort (`q`, 0 to 100). Cells: size change against libwebp and time as a multiple of libwebp's.
This benchmark does not check zenwebp's pixels; the survey found them exact at every method.

| Fixture | libwebp level 6 | m0 q100 | m2 q75 | m4 q75 |
|---|---:|---:|---:|---:|
| `settings@2x` | 64.3 KB, 199 ms | +8%, 1.2× | +2%, 1.6× | +2%, 1.6× |
| `code@2x` | 84.5 KB, 74 ms | +2%, 0.5× | +4%, 1.0× | +4%, 1.0× |
| `chart@2x` | 76.9 KB, 230 ms | +13%, 1.5× | +2%, 1.6× | +0%, 1.8× |
| `article@2x` | 88.7 KB, 260 ms | +8%, 1.3× | +0%, 1.6× | +0%, 1.6× |
| `dark@2x` | 71.9 KB, 51 ms | +9%, 0.6× | +2%, 1.3× | +2%, 1.3× |
| `settings@2x` + shadow | 68.5 KB, 224 ms | +13%, 1.4× | +1%, 1.7× | +1%, 1.7× |
| `code@2x` + shadow | 91.6 KB, 75 ms | +4%, 0.7× | +2%, 1.3× | +2%, 1.3× |
| `chart@2x` + shadow | 81.9 KB, 280 ms | +11%, 1.5× | +2%, 1.6× | +0%, 1.8× |
| `article@2x` + shadow | 94.5 KB, 295 ms | +4%, 1.4× | −4%, 1.5× | +0%, 1.7× |
| `dark@2x` + shadow | 79.3 KB, 58 ms | +22%, 6.5× | +14%, 6.9× | +0%, 1.4× |
| `screenshot.png` | 930.1 KB, 1131 ms | +17%, 1.2× | −2%, 1.3× | −0%, 1.6× |
| `card-over-photo.png` | 598.5 KB, 147 ms | +1%, 1.0× | −0%, 1.7× | −0%, 2.2× |
| **All** | **2330.6 KB** | **+10.1%, 6.5×** | **+0.0%, 6.9×** | **+0.4%, 2.2×** |

| Fixture | m4 q100 | m5 q90 | m6 q100 |
|---|---:|---:|---:|
| `settings@2x` | −0%, 1.8× | −8%, 0.4× | −9%, 7.6× |
| `code@2x` | −14%, 3.9× | −11%, 1.6× | −14%, 37.9× |
| `chart@2x` | −2%, 2.0× | −8%, 0.4× | −9%, 7.4× |
| `article@2x` | −3%, 2.0× | +0%, 2.5× | −26%, 9.9× |
| `dark@2x` | −7%, 2.8× | −4%, 1.6× | −7%, 36.1× |
| `settings@2x` + shadow | −1%, 2.0× | −2%, 2.6× | −5%, 8.7× |
| `code@2x` + shadow | −10%, 1.9× | −10%, 1.8× | −10%, 29.2× |
| `chart@2x` + shadow | −3%, 2.0× | −2%, 2.8× | −4%, 7.5× |
| `article@2x` + shadow | −3%, 2.0× | −1%, 2.5× | −22%, 7.6× |
| `dark@2x` + shadow | −6%, 1.9× | −5%, 1.8× | −6%, 30.1× |
| `screenshot.png` | −3%, 2.3× | −2%, 1.6× | −22%, 6.4× |
| `card-over-photo.png` | −0%, 1.7× | −0%, 2.1× | −0%, 11.3× |
| **All** | **−3.0%, 3.9×** | **−2.6%, 2.8×** | **−12.8%, 37.9×** |

The "All" row gives the total size change and the slowest encode against libwebp. A run
earlier the same day, with the machine under load from other jobs, gave the same sizes and the
same verdicts.

## Apple Silicon

Apple M3 Pro (12 cores), macOS, rustc 1.100.0, the same commands. The Mac was never idle: other
checkouts ran their test suites on it, and the load average was 5 to 15 during every run. The
lossy benchmark ran three times; the lossless one once. Sizes are the same as on the rig in
every run.

| Run | Load average | Balanced | Smallest | Verdict |
|---|---|---|---|---|
| 1 | 6 to 8 | −3.0%, 1.47× | −2.4%, 1.49× | meets |
| 2 | 8 to 15 | −3.0%, 1.36× | −2.4%, 1.50× | Smallest misses |
| 3 | 5 | −3.0%, 1.49× | −2.4%, 1.59× | Smallest misses |

- **Lossy, method 2:** the size bar holds. The time bar is at its limit: zenwebp at method 2
  takes 1.36 to 1.59 times libwebp's time, against 1.32 to 1.33 times on the rig, and Smallest
  misses in two of the three runs. The load makes the times swing by up to 10% between runs,
  so a run on an idle Mac is still needed before the setting is turned on by default. This led
  to [the method choice](#method-choice-apple-silicon): the setting now uses method 1.
- **Lossless:** misses, as on the rig. Method 4 at effort 75 is 0.4% larger and its slowest
  encode takes 1.5 times libwebp's time; method 4 at effort 100 is 3.0% smaller and up to 5.4
  times slower; method 6 is 12.8% smaller and up to 48.8 times slower.

### Lossy, run 3

| Fixture | Balanced, libwebp m2 (off) | Balanced, zenwebp m2 (on) |
|---|---:|---:|
| `photo.png` | 551.4 KB, 81.5, 1061 ms | 490.2 KB, 80.4, 1694 ms |
| `photo-12mp.jpg` | 2524.6 KB, 81.0, 4753 ms | 2502.8 KB, 82.0, 7027 ms |
| `photos/sky.jpg` | 329.7 KB, 81.3, 639 ms | 290.5 KB, 80.8, 946 ms |
| `photos/beach.jpg` | 89.8 KB, 80.7, 332 ms | 88.9 KB, 82.0, 541 ms |
| `mixed/card-over-photo.png` | 598.5 KB, 100.0, 227 ms | 598.5 KB, 100.0, 223 ms |
| **All** | **4094.1 KB, 7014 ms** | **3970.9 KB (−3.0%), 10433 ms (1.49×)** |

| Fixture | Smallest, libwebp m2 (off) | Smallest, zenwebp m2 (on) |
|---|---:|---:|
| `photo.png` | 288.7 KB, 70.7, 995 ms | 277.8 KB, 70.1, 1594 ms |
| `photo-12mp.jpg` | 1658.0 KB, 70.9, 4752 ms | 1616.8 KB, 71.2, 7978 ms |
| `photos/sky.jpg` | 186.1 KB, 71.4, 790 ms | 172.0 KB, 70.9, 980 ms |
| `photos/beach.jpg` | 54.6 KB, 70.9, 319 ms | 54.9 KB, 72.0, 511 ms |
| `mixed/card-over-photo.png` | 598.5 KB, 100.0, 255 ms | 598.5 KB, 100.0, 233 ms |
| **All** | **2786.0 KB, 7112 ms** | **2720.1 KB (−2.4%), 11298 ms (1.59×)** |

### Lossless (totals)

| Setting | Size | Slowest encode |
|---|---|---|
| m0 q100 | +10.1% | 7.1× |
| m2 q75 | +0.0% | 7.1× |
| m4 q75 | +0.4% | 1.5× |
| m4 q100 | −3.0% | 5.4× |
| m5 q90 | −2.6% | 2.1× |
| m6 q100 | −12.8% | 48.8× |

## Method choice (Apple Silicon)

The maintainer asked for a faster setting after the Apple Silicon runs above. Apple M3 Pro,
macOS, release profile, the same lossy benchmark with zenwebp's method and segment count changed
per run (`with_method`, `with_segments`; zenwebp's default is 4 segments). zenwebp 0.4.6 has no
partition count or filter-strength search to turn off: its loop filter strength is a fixed value
from its preset. Three rounds, each running every setting once; no `scripts/test.sh` run was
active (checked with `pgrep` before each setting). Cells: total size change against libwebp
method 2 (the same in every round), then the time as a multiple of libwebp's in rounds 1, 2
and 3.

Load average (1 minute) at the start of each setting: round 1, 4.9 to 9.0; round 2, 2.2 to 8.2;
round 3, 2.7 to 3.9.

| Setting | Balanced | Smallest | ≤ 1.5× in every round |
|---|---|---|---|
| method 0 | +0.9%; 1.15×, 1.06×, 1.11× | +3.7%; 1.11×, 1.14×, 1.12× | yes |
| **method 1** | **+0.9%; 1.09×, 1.13×, 1.13×** | **+3.7%; 1.13×, 1.11×, 1.10×** | **yes** |
| method 2 | −3.0%; 1.49×, 1.54×, 1.50× | −2.4%; 1.65×, 1.46×, 1.51× | no |
| method 2, 2 segments | +0.1%; 1.55×, 1.51×, 1.51× | −0.7%; 1.45×, 1.41×, 1.44× | no |
| method 2, 1 segment | +3.2%; 1.46×, 1.47×, 1.45× | +7.4%; 1.46×, 1.19×, 1.46× | yes |
| method 1, 1 segment | +7.8%; 1.04×, 1.11×, 1.06× | +12.1%; 1.06×, 1.02×, 1.06× | yes |
| method 0, 1 segment | +7.8%; 1.04×, 1.02×, 1.06× | +12.1%; 1.08×, 1.06×, 1.05× | yes |

- No setting meets both bars. The settings that meet the size bar at a preset (method 2, and
  method 2 with 2 segments at Smallest) all go over 1.5 times in at least one round.
- Methods 0 and 1 give the same output. Method 1 is chosen: its slowest round is 1.13 times
  against 1.15 times for method 0, and its total time over the three rounds is 1% lower. The
  difference is within the noise.
- Fewer segments make files 3% to 12% larger for little time saved, so the setting keeps
  zenwebp's default of 4.
- libwebp's own totals: 6.6 to 7.4 s at Balanced and 6.1 to 9.0 s at Smallest.

## Paste-time budget (setting on)

`timing_webp_and_avif_conversions_return_within_the_budget_up_to_6k` in
`engine/tests/time_budget.rs` now converts each input to WebP with the setting off and on, under
the 1 s budget, at Lossless, Balanced and Smallest (screenshot.png, photo.png, photo-12mp.jpg
and a 6K screenshot). The test allows the budget plus one encode (`OVERRUN`, 500 ms). On the M3
Pro it passed three times out of three, load average 2 to 3. In one run with the times printed
(load 4.3), the slowest WebP conversion took 1063 ms with the setting on (photo-12mp.jpg,
Balanced) and 1053 ms with it off (the 6K screenshot, Lossless).
