# Video quality per preset (#125)

The decoder helper encodes a video again with VideoToolbox at a constant quality
(`AVVideoQualityKey`, 0 to 1) for each lossy preset. This benchmark finds those values. It is
not tuned by hand: `VideoQuality.calibrated` in
`app/Sources/ScrunchDecoderService/VideoQuality.swift` must be the table below, and
`VideoQualityCalibrationTests.theTableIsTheBenchmarksOutput` fails when they differ.

## Method

`VideoQualityCalibrationTests.calibrate` (in `app/Tests/ScrunchCoreTests`):

1. It writes three 1 s clips (`VideoFixture`, scenes 0, 1 and 2): 1920 × 1080, 30 fps, H.264 at
   30 Mb/s, no audio. Each frame has a moving gradient, moving shapes, thin lines and a fixed
   grain (8% overlay).
2. For each codec (HEVC, H.264) and lossy preset (Balanced, Smallest), it bisects the qualities
   0.30 to 1.00, in steps of 0.05, for the lowest quality whose three sampled frames (at 1/4, 1/2
   and 3/4 of the clip) all reach the preset's SSIMULACRA2 target against the same frames of the
   clip: 90 for Balanced and 70 for Smallest, the targets the engine uses for images (#152).
   The encode is the app's (`Video.encode`), and the score is the engine's metric
   (`VideoFrameScore`).
3. The value for a codec and preset is the highest of the three clips' values, so every clip
   meets the target.

Run it on a Mac (it takes about 2.5 minutes on an M3 Pro):

```
cd app
SCRUNCH_VIDEO_CALIBRATION=1 swift test --filter VideoQualityCalibrationTests/calibrate
```

It prints the rows below; copy them here and the values into `VideoQuality.calibrated`.

## Result (2026-12-10, M3 Pro, macOS 27.2)

| Codec | Preset | Clip | Lowest passing quality |
|---|---|---|---|
| hevc | balanced | clip 0 | q 0.95: 233% of the original, lowest score 90.3125 |
| hevc | balanced | clip 1 | q 0.95: 236% of the original, lowest score 90.9375 |
| hevc | balanced | clip 2 | q 0.95: 245% of the original, lowest score 90.9375 |
| hevc | smallest | clip 0 | q 0.8: 48% of the original, lowest score 75.625 |
| hevc | smallest | clip 1 | q 0.8: 54% of the original, lowest score 74.21875 |
| hevc | smallest | clip 2 | q 0.8: 52% of the original, lowest score 75.625 |
| h264 | balanced | clip 0 | q 0.95: 218% of the original, lowest score 90.625 |
| h264 | balanced | clip 1 | q 0.95: 221% of the original, lowest score 91.25 |
| h264 | balanced | clip 2 | q 0.95: 228% of the original, lowest score 91.25 |
| h264 | smallest | clip 0 | q 0.75: 41% of the original, lowest score 73.75 |
| h264 | smallest | clip 1 | q 0.75: 44% of the original, lowest score 72.8125 |
| h264 | smallest | clip 2 | q 0.7: 32% of the original, lowest score 70.0 |

The table:

| Codec | Preset | Quality |
|---|---|---|
| hevc | balanced | 0.95 |
| hevc | smallest | 0.8 |
| h264 | balanced | 0.95 |
| h264 | smallest | 0.75 |

## What it shows

- **Balanced rarely shrinks a video.** A score of 90 against the decoded original needs a
  quality of 0.95, and at 0.95 both encoders make a file about twice the size of a 30 Mb/s
  grainy H.264. Scrunch keeps no larger result, so such a video stays as it is. A check on one
  frame of a clean clip (no grain) at 30 Mb/s gave the same answer: HEVC reaches 90.3 only at
  0.9, at 121% of the original. A clean 1080p H.264 at 100 Mb/s, as a screen or camera recorder
  writes at a high bit rate, does shrink: HEVC at 0.95 made 48% of it, scoring 90.3
  (`VideoShrinkTests.aBalancedH264MOVComesOutSmallerAsHEVC`).
- **Smallest shrinks by about half** on the same clips (HEVC at 0.8: 48% to 54%).
- The clips are synthetic. Real footage has other grain and motion; the per-job check on three
  sampled frames keeps a result that misses the target from being written.
