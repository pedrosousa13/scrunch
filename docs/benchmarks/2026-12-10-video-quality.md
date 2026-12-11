# Video quality per preset (#125)

The decoder helper encodes a video again with VideoToolbox at a constant quality
(`AVVideoQualityKey`, 0 to 1) for each lossy preset. This benchmark finds those values. It is
not tuned by hand: `VideoQuality.calibrated` in
`app/Sources/ScrunchDecoderService/VideoQuality.swift` must be the table below, and
`VideoQualityCalibrationTests.theTableIsTheBenchmarksOutput` fails when they differ. The same
test checks the video targets below against `VideoQuality.target(for:)`.

## Video targets

Video has its own SSIMULACRA2 target per lossy preset, separate from the engine's image targets
(`BALANCED_SCORE` 80 and `SMALLEST_SCORE` 70), by the maintainer's decision of 2026-12-10: a
typical phone or screen recording must shrink at Balanced. The per-job check on sampled frames
uses the same targets.

| | Preset | Target |
|---|---|---|
| target | balanced | 80 |
| target | smallest | 65 |

How they were chosen (runs of 2026-12-11, `SCRUNCH_VIDEO_CALIBRATION_TARGETS`, see Method):

| Balanced target | HEVC quality | HEVC size, grainy clips 0 to 2 | HEVC size, clean clip 3 |
|---|---|---|---|
| 90 (first run, 2026-12-10) | 0.95 | 233% to 245% | 121% at 0.9 (one frame) |
| 85 | 0.9 | 139% to 155% | 108% |
| 80 | 0.85 | 77% to 86% | 59% |
| 75 | 0.85 | 77% to 86% | 60% |

| Smallest target | HEVC quality | HEVC size, grainy clips 0 to 2 | HEVC size, clean clip 3 |
|---|---|---|---|
| 70 (first run, 2026-12-10) | 0.8 | 48% to 54% | not run |
| 65 | 0.75 | 25% to 29% | 31% |
| 60 | 0.75 | 25% to 29% | 31% |
| 50 | 0.7 | 14% to 16% | 26% |

- **Balanced 80** is the highest target at which every clip comes out smaller under HEVC. At 85
  the grainy clips need 0.9 and grow by half; the clips' lowest score at 0.85 is 81.25, so a
  target between 81.25 and 85 also needs 0.9. Below 80 HEVC still needs 0.85 (the qualities step
  by 0.05), so a lower target only weakens the guarantee. 80 is also the image Balanced target.
- **Smallest 65** is clearly below Balanced and its output is about a third of Balanced's (25% to
  31% of the original against 59% to 86%). 70 needs 0.8 and gives about twice the size of 65; 60
  gives the same quality as 65, so 65 keeps the stricter target.

## Method

`VideoQualityCalibrationTests.calibrate` (in `app/Tests/ScrunchCoreTests`):

1. It writes four 1 s clips (`VideoFixture`): 1920 × 1080, 30 fps, H.264 at 30 Mb/s, no audio.
   Each frame has a moving gradient, moving shapes and thin lines. Clips 0, 1 and 2 (scenes 0, 1
   and 2) have a fixed grain (8% overlay), as a phone recording has; clip 3 (scene 0) has none,
   as a screen recording.
2. For each codec (HEVC, H.264) and lossy preset (Balanced, Smallest), it bisects the qualities
   0.30 to 1.00, in steps of 0.05, for the lowest quality whose three sampled frames (at 1/4, 1/2
   and 3/4 of the clip) all reach the preset's video target against the same frames of the clip.
   The encode is the app's (`Video.encode`), and the score is the engine's metric
   (`VideoFrameScore`).
3. The value for a codec and preset is the highest of the four clips' values, so every clip
   meets the target. It then encodes each clip at that value and prints its size, which says
   whether the clip shrinks.

Run it on a Mac (it takes about 3.5 minutes on an M3 Pro):

```
cd app
SCRUNCH_VIDEO_CALIBRATION=1 swift test --filter VideoQualityCalibrationTests/calibrate
```

`SCRUNCH_VIDEO_CALIBRATION_TARGETS=balanced:85,smallest:60` runs it at other targets, to choose
them. It prints the rows below; copy them here and the values into `VideoQuality.calibrated`.

## Result (2026-12-11, M3 Pro, macOS 27.2)

Lowest passing quality per clip:

| Codec | Preset | Clip | Lowest passing quality |
|---|---|---|---|
| hevc | balanced | clip 0 | q 0.85: 77% of the original, lowest score 82.1875 |
| hevc | balanced | clip 1 | q 0.85: 86% of the original, lowest score 81.25 |
| hevc | balanced | clip 2 | q 0.85: 86% of the original, lowest score 81.875 |
| hevc | balanced | clip 3 | q 0.7: 26% of the original, lowest score 82.1875 |
| hevc | smallest | clip 0 | q 0.75: 25% of the original, lowest score 66.3671875 |
| hevc | smallest | clip 1 | q 0.75: 29% of the original, lowest score 66.09375 |
| hevc | smallest | clip 2 | q 0.75: 26% of the original, lowest score 68.28125 |
| hevc | smallest | clip 3 | q 0.45: 9% of the original, lowest score 66.3671875 |
| h264 | balanced | clip 0 | q 0.8: 60% of the original, lowest score 80.0 |
| h264 | balanced | clip 1 | q 0.85: 92% of the original, lowest score 83.75 |
| h264 | balanced | clip 2 | q 0.85: 93% of the original, lowest score 84.0625 |
| h264 | balanced | clip 3 | q 0.7: 37% of the original, lowest score 82.5 |
| h264 | smallest | clip 0 | q 0.7: 31% of the original, lowest score 68.5546875 |
| h264 | smallest | clip 1 | q 0.7: 33% of the original, lowest score 68.28125 |
| h264 | smallest | clip 2 | q 0.7: 32% of the original, lowest score 69.921875 |
| h264 | smallest | clip 3 | q 0.45: 16% of the original, lowest score 65.8203125 |

Each clip at the table's quality:

| Codec | Preset | Clip | Result |
|---|---|---|---|
| hevc | balanced | clip 0 at q 0.85 | 77% of the original, lowest score 82.1875 |
| hevc | balanced | clip 1 at q 0.85 | 86% of the original, lowest score 81.25 |
| hevc | balanced | clip 2 at q 0.85 | 86% of the original, lowest score 81.875 |
| hevc | balanced | clip 3 at q 0.85 | 59% of the original, lowest score 87.8125 |
| hevc | smallest | clip 0 at q 0.75 | 25% of the original, lowest score 66.3671875 |
| hevc | smallest | clip 1 at q 0.75 | 29% of the original, lowest score 66.09375 |
| hevc | smallest | clip 2 at q 0.75 | 26% of the original, lowest score 68.28125 |
| hevc | smallest | clip 3 at q 0.75 | 31% of the original, lowest score 83.8671875 |
| h264 | balanced | clip 0 at q 0.85 | 83% of the original, lowest score 84.6875 |
| h264 | balanced | clip 1 at q 0.85 | 92% of the original, lowest score 83.75 |
| h264 | balanced | clip 2 at q 0.85 | 93% of the original, lowest score 84.0625 |
| h264 | balanced | clip 3 at q 0.85 | 72% of the original, lowest score 88.75 |
| h264 | smallest | clip 0 at q 0.7 | 31% of the original, lowest score 68.5546875 |
| h264 | smallest | clip 1 at q 0.7 | 33% of the original, lowest score 68.28125 |
| h264 | smallest | clip 2 at q 0.7 | 32% of the original, lowest score 69.921875 |
| h264 | smallest | clip 3 at q 0.7 | 37% of the original, lowest score 82.5 |

The table:

| Codec | Preset | Quality |
|---|---|---|
| hevc | balanced | 0.85 |
| hevc | smallest | 0.75 |
| h264 | balanced | 0.85 |
| h264 | smallest | 0.7 |

## What it shows

- **Balanced shrinks a typical recording.** At the video target of 80, HEVC at 0.85 makes 77% to
  86% of a grainy 30 Mb/s H.264 and 59% of a clean one
  (`VideoShrinkTests.aTypical30MbpsH264ShrinksAtBalanced`). At the first run's target of 90 it
  needed 0.95 and made about twice the size, so such a video stayed as it was.
- **Smallest shrinks to about a quarter to a third** (HEVC at 0.75: 25% to 31%).
- **H.264 is the fallback, not the better encoder.** At the same quality it is larger than HEVC
  on every clip, but still smaller than the original.
- The clips are synthetic. Real footage has other grain and motion; the per-job check on three
  sampled frames keeps a result that misses the target from being written.
