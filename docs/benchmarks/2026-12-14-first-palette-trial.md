# Benchmark: the first palette trial's estimate (2026-12-14)

For #281. Raw numbers, one record per run, are in the JSON file next to this one.

## Headline

The old estimate for the first palette trial, 2 × the setup time, refused trials that would
have fit. Smallest on `photo.png` with the 1 s budget: 24 wrong refusals in 60 runs (40%),
20 of them in the 30 runs in a new process. Each one wrote the lossless PNG (4.8 MB) in place of
the palette PNG (1.7 MB). The threshold in #281 is 5% of the runs of any case, so the engine
changed: the first trial is now estimated at 1.25 × the setup time
(`first_trial_estimate` in `engine/src/png_search.rs`). In a rerun of the same cases, `photo.png`
had no refusals, and the screenshot had 1 wrong refusal in 60 runs (1.7%). In a second rerun at
a low load, neither case had a refusal. No first trial that started ended past the budget,
before or after.

The cause: the setup (`Trials::new`, the metric's reference) takes much longer in a new process
than in a warm one, and the trial does not. On `photo.png` the setup took 80 to 409 ms and the
first trial 320 to 464 ms. In a new process, the trial took 0.9 to 1.3 × the setup, so
2 × the setup asked for up to twice the time the trial needed.

## Setup

- Machine: rig, AMD Ryzen 5 7600 (6 cores, 12 threads), Linux. Engine at `21e204a` plus the
  probe below, release build.
- Load: the rig was not idle. Two other programs used about 1.6 cores the whole time. In the
  first three sets, the 1-minute load average was 2.2 to 10.2 during the runs. For the last set,
  "after, low load", each batch started only when the 1-minute load average was below 2.0
  (checked every 60 s): it was 1.4 to 1.9 at the start of each batch, and at most 4.3 after a
  batch, from the runs themselves. The JSON has the load before each batch of every set
  (`load_before_batch`), and its runs are in the order they ran.
- Fixtures: `engine/tests/fixtures/photo.png` (1920 × 1440, photo) and
  `engine/tests/fixtures/screenshot.png` (2880 × 1800, the opaque screenshot of the benchmark
  set).
- Each run: `optimize` with Smallest and a 1000 ms budget, with the options the benchmark uses
  (`bench/src/main.rs`, `scrunch_once`).
- Runs: 60 per case. 30 in one process, one after the other, and 30 as separate processes (a new
  process for each run, as `scripts/bench.sh` runs them).
- Probe: a temporary feature, `first-trial-probe`, logged, for each run, the setup time, the
  estimate, the time left at the first trial's `Deadline::allows` check, whether the check
  refused, and the first trial's real time. A refused trial was then run with no budget to get
  its real time, and its result thrown away. The probe is commit `741f1a5`, reverted in
  `66e05d0`; both stay in the commit history of the PR for #281, so the probe can be applied
  again. The low-load set used the probe on top of the 1.25 estimate, not committed.
- Records: one per run, for the first trial of the first quantizer (libimagequant) only.
  quantette's first trial was not recorded (see "Not measured: quantette" below).
- A wrong refusal: the check refused, and the real trial time was less than the time left at
  the check.
- Ratio: the real first-trial time divided by the estimate. Under 1, the estimate was too high.

## Before: 2 × the setup

| Case | Runs | Refusals | Wrong refusals | Ratio min | Ratio median | Ratio max |
|---|---:|---:|---:|---:|---:|---:|
| `photo.png`, all | 60 | 24 | 24 (40%) | 0.47 | 0.57 | 2.60 |
| `photo.png`, one process | 30 | 4 | 4 | 0.50 | 1.91 | 2.60 |
| `photo.png`, new processes | 30 | 20 | 20 | 0.47 | 0.54 | 0.65 |
| `screenshot.png`, all | 60 | 1 | 1 (1.7%) | 0.58 | 1.05 | 2.69 |
| `screenshot.png`, one process | 30 | 1 | 1 | 0.58 | 1.28 | 2.69 |
| `screenshot.png`, new processes | 30 | 0 | 0 | 0.87 | 1.02 | 1.17 |

A first run of the same cases, with an earlier version of the probe and a busier rig, had more
wrong refusals on the screenshot: `photo.png` 8 of 60, `screenshot.png` 10 of 60 (in the JSON as
`first-run`). Every refusal in both runs was a wrong refusal.

Raw numbers, `photo.png`, new processes (ms):

| | min | median | max |
|---|---:|---:|---:|
| Setup | 298 | 324 | 409 |
| Estimate (2 × setup) | 596 | 648 | 819 |
| Time left at the check | 546 | 631 | 660 |
| Real first trial | 320 | 356 | 412 |

The time left at the check was always more than the real trial. In one process, the setup took
80 to 105 ms in 22 of 30 runs and 292 to 357 ms in the other 8; the trial took 331 to 464 ms.

## After: 1.25 × the setup

Load 2.2 to 6.4 at the start of each batch:

| Case | Runs | Refusals | Wrong refusals | Ratio min | Ratio median | Ratio max |
|---|---:|---:|---:|---:|---:|---:|
| `photo.png`, all | 60 | 0 | 0 (0%) | 0.73 | 0.95 | 6.62 |
| `photo.png`, one process | 30 | 0 | 0 | 0.79 | 3.61 | 6.62 |
| `photo.png`, new processes | 30 | 0 | 0 | 0.73 | 0.86 | 1.03 |
| `screenshot.png`, all | 60 | 1 | 1 (1.7%) | 0.59 | 1.32 | 2.33 |
| `screenshot.png`, one process | 30 | 0 | 0 | 0.89 | 1.12 | 2.33 |
| `screenshot.png`, new processes | 30 | 1 | 1 | 0.59 | 1.64 | 1.97 |

The one wrong refusal: a setup of 538 ms with 433 ms left, against a trial of 397 ms. The
estimate would have refused it even at 1 × the setup.

### After, low load

The same cases again, at a 1-minute load average below 2.0 at the start of each batch:

| Case | Runs | Refusals | Wrong refusals | Ratio min | Ratio median | Ratio max |
|---|---:|---:|---:|---:|---:|---:|
| `photo.png`, all | 60 | 0 | 0 (0%) | 0.68 | 1.05 | 6.95 |
| `photo.png`, one process | 30 | 0 | 0 | 0.84 | 3.48 | 6.95 |
| `photo.png`, new processes | 30 | 0 | 0 | 0.68 | 0.85 | 2.24 |
| `screenshot.png`, all | 60 | 0 | 0 (0%) | 0.73 | 1.14 | 2.01 |
| `screenshot.png`, one process | 30 | 0 | 0 | 0.73 | 1.12 | 1.23 |
| `screenshot.png`, new processes | 30 | 0 | 0 | 0.93 | 1.63 | 2.01 |

Raw numbers, new processes (ms):

| | `photo.png` min | median | max | `screenshot.png` min | median | max |
|---|---:|---:|---:|---:|---:|---:|
| Setup | 110 | 291 | 361 | 180 | 200 | 357 |
| Estimate (1.25 × setup) | 138 | 364 | 451 | 225 | 250 | 446 |
| Time left at the check | 579 | 668 | 849 | 614 | 771 | 793 |
| Real first trial | 306 | 308 | 432 | 374 | 406 | 472 |

At the lower load, the result is the same as in the first "after" set: under the threshold in
both cases, so the conclusion does not change. The time left at the check was at least 82 ms
more than the estimate in every run.

Trials that started and ended past the budget: none, before or after. A trial that starts later
than before is still bounded by the check before the setup (`Deadline::allows_first` with the
worst-case palette-trial rate and `LAST_STEP_SLACK`).

## Other findings

- Lossless output with no refusal. After the change, `photo.png` still wrote the lossless PNG in
  4 of 60 runs (1005 to 1050 ms), and in 3 of 60 at the low load (1010 to 1012 ms), with the
  first trial started and done in time. The first run with the old estimate had 7 such runs.
  The time runs out later in the search, in the trials of the binary search or before the final
  encode, not at the first trial. Estimates for later trials are outside #281.
- The budget timing test. `timing_every_preset_returns_within_the_budget_on_the_fixture_set`
  failed on the rig both with the old estimate (1 of 3 runs) and the new one (4 of 6), always on
  the 6K window with a shadow at the 1.25 s budget (1.76 to 1.82 s, against 1.75 s). The probe
  showed that this case never reaches the first trial on the rig: the setup alone takes 1.0 to
  1.8 s at that size and ends the search. So the estimate does not change it. The rig was loaded
  (see Setup).
- Not measured on the Mac. The old comment's Mac figure (a 6K opaque screenshot: setup 340 ms,
  trial 700 ms) has a ratio near 2. There, the new estimate can start a trial that ends up to
  about 0.75 × the setup past the budget (about 275 ms), which writes no palette PNG. The Timing
  step on the Mac covers this case.
- Not measured: quantette. `lossy()` passes the same first-trial estimate to the search with
  the first quantizer and to the search with quantette, so the 1.25 estimate also changes
  quantette's first-trial check. The quantette search is out of scope in #281, and the probe
  recorded only the first quantizer's first trial. In none of the 480 runs did quantette run: its
  search starts only when 1.5 × the first quantizer's whole search (`QUANTETTE_TIME_FACTOR`)
  still fits in the time left. That check, and the check before the setup, still bound a
  quantette trial that the lower estimate lets start.
