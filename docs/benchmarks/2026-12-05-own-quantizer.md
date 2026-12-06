# Benchmark: the engine's own PNG quantizer (2026-12-05)

The own RGBA quantizer of #184 (`engine/src/quantize.rs`) against libimagequant 4.4.1, through
the engine's palette search, measured with the encoder survey harness (`bench/survey`, #179).
Scrunch only; no competitor runs. The numbers are from the rig machine, then from an M3 Pro
([Apple Silicon](#apple-silicon)).

## Headline

The chosen approach meets every point of the parity bar on the rig, at both presets. Sizes are
totals in KB, against libimagequant's (or today's keep-the-smaller, for opaque images):

| Bar (from #184) | Balanced (80) | Smallest (70) |
|---|---|---|
| Shadow screenshots: total within 2% | 395.2 against 424.9 (−7%) | 347.6 against 376.2 (−8%) |
| No shadow fixture more than 10% larger | largest +4% | largest −1% |
| Opaque, with quantette: no larger than today | 341.0 against 354.3 | 314.2 against 317.0 |
| `screenshot.png` passes with a palette | 327.8, 256 colors (−24%) | 244.8, 128 colors (−25%) |
| Search at most 1.5 times as long, per group | 0.81 to 0.89 times | 0.81 to 0.90 times |

"Today" here is 354.3 KB at Balanced where the survey says 354.2 KB: the same outputs, rounded
from a different sum. `photo.png`, which libimagequant cannot bring to Balanced at all (it writes
the lossless 4725 KB), gets a 256-color palette at 1541.5 KB; quantette's 1429.8 KB still wins
there in the engine.

The bar holds on Apple Silicon too: the sizes are the same to the byte, and the search takes
0.85 to 0.95 times as long as libimagequant's.

The setting stays off by default, as #184 says: turning it on and removing libimagequant is a
later change.

## Setup

- Machine: the rig, AMD Ryzen 5 7600 (6 cores, 12 threads), Linux 7.0.0 (x86-64).
- Build: release profile, rustc 1.100.0.
- Code: branch `pedrosousa13/issue-184-rgba-quantizer-in-rust`.
- Harness: `target/release/scrunch-encoder-survey png-quant-own`. It runs libimagequant, the
  own quantizer and quantette through the engine's palette search (sizes 2 to 256, plain first,
  then Floyd–Steinberg dithered; the winner through oxipng level 2), and scores every trial with
  the engine's SSIMULACRA2, images with alpha over the dark and the light background.
- Fixtures: as in the [survey](2026-12-05-own-encoders-survey.md): the 10 realistic screenshots,
  the same 10 as windows with a transparent drop shadow, `screenshot.png` and `photo.png`.
- Size: KB = 1000 bytes. Times: wall clock of the whole search, mostly the metric.

## What the metric rewards

Three facts from the fixtures shaped the quantizer:

- **The metric composites alpha over two backgrounds** (fast-ssim2: 0.1 and 0.9, in encoded
  sRGB values) and keeps the lower score. So the quantizer compares colors the same way: each
  color is a point in six dimensions, Oklab over each background. In premultiplied encoded
  values both composites are linear, so a cluster's mean there is a real RGBA color.
- **Errors next to edges are masked.** Weighting each color by its pixel count alone puts the
  small palettes on the large flat areas, and the 8-color palettes miss the target that
  libimagequant meets (`settings@1x`: 69.9 against 74.1). A pixel whose 3 × 3 neighborhood has
  a lightness step counts less, `1 / (1 + 32 × step)`. The neighborhood must be 3 × 3, not the 4
  nearest pixels, or text strokes on 2x screenshots are not masked (`settings@2x` at 8 colors:
  65.3 with the 4 nearest, 71.9 with 3 × 3; libimagequant 72.0).
- **A shadow's gradient takes entries the window needs.** On `chart@1x` with a shadow at 16
  colors, the quantizer gave 8 entries to the shadow's alpha levels and lost the chart's light
  fill and grays: 63.7 against libimagequant's 73.3, which keeps 5 shadow levels. Counting partly
  transparent pixels half gives 74.2.

## Approaches tried

The approaches, each built on the one before:

1. Median cut and k-means in the metric's space, each color weighted by its pixel count.
2. As 1, with masking on the 4 nearest pixels (`1 / (1 + 16 × step)`).
3. As 1, with masking on the 3 × 3 neighborhood (`1 / (1 + 32 × step)`).
4. As 3, with partly transparent pixels counted half. **Chosen.**

Each row is the full harness on the 20 screenshots (`png-quant-own screenshot`). Totals in KB.
Shadow totals are against libimagequant; opaque totals are the engine's keep-the-smaller with
quantette, against today's. "Over 10%" counts shadow fixtures more than 10% larger than
libimagequant, at Balanced / Smallest.

| Approach | Balanced, shadow | Balanced, opaque | Smallest, shadow | Smallest, opaque | Over 10% |
|---|---:|---:|---:|---:|---|
| 1 | 420.7 (−1%) | 365.5 (+3%) | 372.9 (−1%) | 330.9 (+4%) | 0 / 1 |
| 2 | 394.0 (−7%) | 339.8 (−4%) | 348.8 (−7%) | 324.1 (+2%) | 0 / 1 |
| 3 | 395.0 (−7%) | 341.0 (−4%) | 347.1 (−8%) | 314.2 (−1%) | 0 / 2 |
| **4** | **395.2 (−7%)** | **341.0 (−4%)** | **347.6 (−8%)** | **314.2 (−1%)** | **0 / 0** |

Approach 1 misses the opaque bar at both presets (+3% and +4%): its small palettes miss the
target where libimagequant's pass.
Approach 2 misses the opaque bar at Smallest (+2%): `settings@2x` needs 16 colors where
libimagequant passes at 8. Approach 3 misses the 10% bar on two shadow fixtures at Smallest
(`settings@1x` +17%, `chart@1x` +16%). Approach 4 is the only one that meets every point.

Tried on the @1x fixtures and dropped, because they changed nothing or made things worse:

- Pixel counts raised to a power below 1 (0.5, 0.75), to give rare colors more say: Smallest
  10% and 8% larger with alpha.
- Lightness weighted 0.7 or 2 times against the color axes: up and down by fixture, no gain.
- More k-means rounds (40, to convergence): the same palettes; k-means has converged by 8.
- A second start for small palettes (greedy farthest-color seeds), keeping the lower error: the
  median cut start always had the lower error.
- Weighting large errors more in k-means (a fourth-power term): no change at 16 colors.

## The chosen quantizer

`quantize(rgba, width, height, size, dither, stop) -> Option<Quantized>`:

1. A histogram of the distinct colors, each weighted by its pixels' masking, partly transparent
   colors at half. Fully transparent pixels are left out. Above 65 536 colors (photos), the
   clustering runs on colors merged by their high bits; each pixel is still mapped from its
   exact color.
2. When some pixel is fully transparent, entry 0 is `(0, 0, 0, 0)` and stays fixed.
3. A variance-based median cut, then at most 8 k-means rounds, until a round gains under 0.5%.
4. Each pixel goes to the nearest entry, or, when the search asks for dithering, Floyd–Steinberg
   in the six-dimensional space, in serpentine order. Fully transparent pixels keep entry 0 and
   pass no error on. A pixel takes at most 0.1 of error per axis from its neighbors (Oklab
   lightness runs 0 to 1), so a color that no entry comes near does not build up an error that
   streaks into the next area.
5. It checks `stop` (the engine's `Deadline`: the cancel and the time budget) every 32 rows of
   each pass over the pixels (masking, histogram, mapping, dithering), after each k-means round,
   and returns None. An image with no pixels also returns None.

It is the engine's own code, written for #184. Oklab is Björn Ottosson's published color space;
the median cut, k-means and Floyd–Steinberg are the textbook algorithms. No code is copied from
libimagequant or any other quantizer.

### The dithering limit

The limit on the carried error (step 4) came after the runs above. A rerun of the harness with it
on the rig gives the same output sizes, to the byte, at both presets: the shadow totals 395.2 KB
(−7%) and 347.6 KB (−8%), the opaque totals 341.0 KB and 314.2 KB, `screenshot.png` 327.8 KB and
244.8 KB, and no shadow fixture more than 10% larger (largest +4% at Balanced). No own-quantizer
winner on these fixtures is dithered, so the limit does not change them. The search takes 0.81
to 0.90 times as long as libimagequant's per group.

## Other permissive approaches

The #179 survey ([png-quant table](2026-12-05-own-encoders-survey.md)) measured the permissive
quantizers that the engine could use instead of writing its own. NeuQuant (MIT) was 7% larger
than libimagequant on the screenshots with a shadow and has no dithering, so `screenshot.png`
fell back to lossless. exoquant (MIT) was 38% larger. Neither meets the 2% bar, which is why
#184 writes its own quantizer; the own quantizer is 7% to 8% smaller there.

## Apple Silicon

The same harness on the Mac, on the branch with the app wiring:

- Machine: Apple M3 Pro (12 cores), macOS 27.2.1 (arm64). Other work ran on the machine at the
  same time (load average 7.8), so the times are high on both sides; the ratios compare runs
  made side by side.
- Build: release profile, rustc 1.100.0.

Every output size, score and palette size is the same as on the rig, so the size points of the
bar hold as above. Only the times differ:

| Bar (from #184) | Balanced (80) | Smallest (70) |
|---|---|---|
| Shadow screenshots: total within 2% | 395.2 against 424.9 (−7%) | 347.6 against 376.2 (−8%) |
| No shadow fixture more than 10% larger | largest +4% (`code@1x`) | largest −1% (`settings@1x`) |
| Opaque, with quantette: no larger than today | 341.0 against 354.3 | 314.2 against 317.0 |
| `screenshot.png` passes with a palette | 327.8, 256 colors (−24%) | 244.8, 128 colors (−25%) |
| Search at most 1.5 times as long, per group | 0.85 to 0.95 times | 0.83 to 0.93 times |

Search times per group, libimagequant against the own quantizer, in ms:

| Group | Balanced | Smallest |
|---|---|---|
| Opaque screenshots | 3484 against 2967 (0.85) | 3055 against 2630 (0.86) |
| Screenshots with shadow | 5879 against 5612 (0.95) | 5859 against 5447 (0.93) |
| Other | 2434 against 2261 (0.93) | 3064 against 2536 (0.83) |

## Gaps

- **Memory.** A quantization keeps about 12 bytes per pixel of its own (each pixel's color slot
  and importance), on top of the decoded pixels. libimagequant's own use is not measured here.
- **Each trial rebuilds the histogram.** The search times are below libimagequant's anyway; a
  histogram kept across trials would cut them further.

## Rerun

```sh
cargo build --release -p scrunch-encoder-survey
target/release/scrunch-encoder-survey png-quant-own
```

It prints both presets with the machine and build on the first line; about 2 minutes on the rig.
An optional second argument keeps the fixtures whose name contains it. The engine's own
benchmark prints both quantizers too:

```sh
cargo test --release -p scrunch-engine --test benchmark lossy_png_search -- \
    --ignored --nocapture --test-threads 1
```
