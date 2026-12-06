//! The engine's own RGBA palette quantizer (#184): up to 256 colors with alpha, optionally
//! Floyd–Steinberg dithered. Written for the engine; see
//! docs/benchmarks/2026-12-05-own-quantizer.md for the approaches tried and the numbers.
//!
//! Colors are compared as the metric sees them (`score.rs`): composited over a dark and a light
//! background, in the encoded sRGB values, then converted to Oklab, a perceptual color space.
//! Each color is a point in six dimensions, Oklab over each background, and the distance is the
//! squared Euclidean distance between points. An alpha error then costs what it costs the
//! metric: little where the color is near both backgrounds, much where it is not.
//!
//! Each color counts by its pixels, weighted by how visible an error is there. An error in a
//! flat area shows; the same error next to an edge or in a busy area is masked, so those pixels
//! count less (visual masking). Partly transparent pixels count half: on screenshots with a drop
//! shadow, the shadow's gradient otherwise takes entries that the window's colors need more.
//!
//! The palette comes from a variance-based median cut, refined with weighted k-means. Palette
//! entries are means in premultiplied sRGB values, where both composites are linear, so the mean
//! of a cluster is a real RGBA color. When the image has fully transparent pixels, one palette
//! entry is fully transparent. Those pixels use it, and so does any other pixel whose nearest
//! entry it is (a faint one, for example).

use std::collections::HashMap;
use std::hash::{BuildHasherDefault, Hasher};

use rayon::prelude::*;

/// A palette of at most the asked size, and one palette index per pixel, row by row.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Quantized {
    pub palette: Vec<[u8; 4]>,
    pub indices: Vec<u8>,
}

/// The backgrounds the metric composites images with alpha over, in encoded sRGB values
/// (fast-ssim2, after libjxl's ssimulacra2).
const BACKGROUNDS: [f32; 2] = [0.1, 0.9];

/// A color as the metric sees it: Oklab over the dark background, then over the light one.
type Point = [f32; 6];

/// A color in premultiplied encoded sRGB values: red, green and blue times alpha, then alpha,
/// each 0 to 1.
type Premultiplied = [f32; 4];

/// At most this many colors are clustered. An image with more (a photo) is clustered on its
/// colors merged by their high bits; every pixel is still mapped from its exact color.
const MAX_CLUSTERED_COLORS: usize = 1 << 16;

/// How much an edge masks errors: a pixel whose 3 × 3 neighborhood spans a lightness step of
/// `c` (0 to 1) counts `1 / (1 + MASKING * c)`.
const MASKING: f32 = 32.0;

/// How much a partly transparent pixel counts, against an opaque one.
const PARTLY_TRANSPARENT_WEIGHT: f64 = 0.5;

/// k-means rounds after the median cut, at most. Each round moves every entry to the mean of
/// the colors nearest it.
const KMEANS_ROUNDS: usize = 8;

/// k-means stops early once a round lowers the total error by less than this fraction.
const KMEANS_MIN_GAIN: f64 = 0.005;

/// Quantizes 8-bit straight-alpha RGBA pixels (`width` × `height`, row by row) to a palette of
/// at most `size` colors (2 to 256, clamped). Fully transparent pixels stay fully transparent.
/// `dither` turns on Floyd–Steinberg dithering. None when `stop` stopped it (it is checked
/// between the stages and every few rows of each pass), and when the image has no pixels.
pub fn quantize(
    rgba: &[u8],
    width: u32,
    height: u32,
    size: u16,
    dither: bool,
    stop: &impl enough::Stop,
) -> Option<Quantized> {
    if width == 0 || height == 0 {
        return None;
    }
    let pixels = rgba.as_chunks::<4>().0;
    let width = width as usize;
    assert_eq!(
        pixels.len(),
        width * height as usize,
        "pixels and size match"
    );
    let size = usize::from(size.clamp(2, 256));
    let histogram = Histogram::new(pixels, width, stop)?;
    let palette = palette(&histogram, size, stop)?;
    let nearest = Nearest::new(&palette);
    let indices = if dither {
        dithered(pixels, width, &histogram, &nearest, stop)?
    } else {
        plain(&histogram, &nearest, width, stop)?
    };
    Some(Quantized {
        palette: palette.iter().map(|e| e.rgba).collect(),
        indices,
    })
}

/// A multiply-and-rotate hasher for the 32-bit colors of a histogram: much faster than the
/// default, and the keys are not chosen by an attacker to collide (a crafted image can only
/// slow its own quantization).
#[derive(Default)]
struct ColorHasher(u64);

impl Hasher for ColorHasher {
    fn finish(&self) -> u64 {
        self.0
    }

    fn write(&mut self, bytes: &[u8]) {
        for &b in bytes {
            self.write_u32(u32::from(b));
        }
    }

    fn write_u32(&mut self, n: u32) {
        self.0 = (self.0 ^ u64::from(n))
            .wrapping_mul(0x9e37_79b9_7f4a_7c15)
            .rotate_left(29);
    }
}

type ColorMap<V> = HashMap<u32, V, BuildHasherDefault<ColorHasher>>;

/// One distinct color of the image.
struct Color {
    rgba: [u8; 4],
    /// How many pixels have it, weighted by their importance.
    weight: f64,
    point: Point,
}

/// The distinct colors of the image, but fully transparent pixels, and which one each pixel
/// has.
struct Histogram {
    colors: Vec<Color>,
    /// Per pixel, its color's index in `colors`, or [`CLEAR`].
    slots: Vec<u32>,
    /// Some pixel is fully transparent.
    has_clear: bool,
}

/// The slot of a fully transparent pixel.
const CLEAR: u32 = u32::MAX;

impl Histogram {
    /// None when `stop` stopped it.
    fn new(pixels: &[[u8; 4]], width: usize, stop: &impl enough::Stop) -> Option<Self> {
        let mut index: ColorMap<u32> = ColorMap::default();
        let mut found: Vec<([u8; 4], f64)> = Vec::new();
        let mut has_clear = false;
        let weights = importance(pixels, width, stop)?;
        let mut slots = Vec::with_capacity(pixels.len());
        let rows = pixels.chunks(width).zip(weights.chunks(width));
        for (y, (row, row_weights)) in rows.enumerate() {
            if y % STOP_ROWS == 0 {
                stop.check().ok()?;
            }
            slots.extend(row.iter().zip(row_weights).map(|(&p, &weight)| {
                if p[3] == 0 {
                    has_clear = true;
                    return CLEAR;
                }
                let slot = *index.entry(u32::from_le_bytes(p)).or_insert_with(|| {
                    found.push((p, 0.0));
                    (found.len() - 1) as u32
                });
                found[slot as usize].1 += f64::from(weight);
                slot
            }));
        }
        let colors = found
            .into_par_iter()
            .map(|(rgba, weight)| Color {
                rgba,
                weight: if rgba[3] < 255 {
                    weight * PARTLY_TRANSPARENT_WEIGHT
                } else {
                    weight
                },
                point: point(rgba),
            })
            .collect();
        Some(Self {
            colors,
            slots,
            has_clear,
        })
    }
}

/// How much each pixel's error shows, 0 to 1: 1 in a flat area, less where its 3 × 3
/// neighborhood has an edge ([`MASKING`]). Lightness here is a quick luma of the color over a
/// mid gray, 0 to 1. None when `stop` stopped it.
fn importance(pixels: &[[u8; 4]], width: usize, stop: &impl enough::Stop) -> Option<Vec<f32>> {
    let lightness: Vec<f32> = pixels
        .iter()
        .map(|p| {
            let alpha = f32::from(p[3]) / 255.0;
            let luma = (2.0 * f32::from(p[0]) + 5.0 * f32::from(p[1]) + f32::from(p[2])) / 2040.0;
            alpha * luma + (1.0 - alpha) * 0.5
        })
        .collect();
    let height = pixels.len() / width;
    let mut weights = vec![0.0; pixels.len()];
    weights
        .par_chunks_mut(width)
        .enumerate()
        .try_for_each(|(y, row)| {
            if y % STOP_ROWS == 0 {
                stop.check().ok()?;
            }
            let rows = y.saturating_sub(1)..(y + 2).min(height);
            for (x, weight) in row.iter_mut().enumerate() {
                let here = lightness[y * width + x];
                let columns = x.saturating_sub(1)..(x + 2).min(width);
                let mut step = 0f32;
                for ny in rows.clone() {
                    for nx in columns.clone() {
                        step = step.max((here - lightness[ny * width + nx]).abs());
                    }
                }
                *weight = 1.0 / (1.0 + MASKING * step);
            }
            Some(())
        })?;
    Some(weights)
}

/// sRGB transfer function: an encoded value (0 to 1) to linear light.
fn linear(encoded: f32) -> f32 {
    if encoded <= 0.04045 {
        encoded / 12.92
    } else {
        ((encoded + 0.055) / 1.055).powf(2.4)
    }
}

/// Linear sRGB to Oklab (Björn Ottosson, 2020).
fn oklab([r, g, b]: [f32; 3]) -> [f32; 3] {
    let l = (0.412_221_47 * r + 0.536_332_55 * g + 0.051_445_995 * b).cbrt();
    let m = (0.211_903_5 * r + 0.680_699_5 * g + 0.107_396_96 * b).cbrt();
    let s = (0.088_302_46 * r + 0.281_718_85 * g + 0.629_978_7 * b).cbrt();
    [
        0.210_454_26 * l + 0.793_617_8 * m - 0.004_072_047 * s,
        1.977_998_5 * l - 2.428_592_2 * m + 0.450_593_7 * s,
        0.025_904_037 * l + 0.782_771_77 * m - 0.808_675_77 * s,
    ]
}

/// Where the metric sees `rgba`.
fn point(rgba: [u8; 4]) -> Point {
    let alpha = f32::from(rgba[3]) / 255.0;
    let mut point = [0.0; 6];
    for (half, background) in point.as_chunks_mut::<3>().0.iter_mut().zip(BACKGROUNDS) {
        let shown = [0, 1, 2]
            .map(|c| linear(alpha * f32::from(rgba[c]) / 255.0 + (1.0 - alpha) * background));
        *half = oklab(shown);
    }
    point
}

fn premultiplied(rgba: [u8; 4]) -> Premultiplied {
    let alpha = f32::from(rgba[3]) / 255.0;
    [
        alpha * f32::from(rgba[0]) / 255.0,
        alpha * f32::from(rgba[1]) / 255.0,
        alpha * f32::from(rgba[2]) / 255.0,
        alpha,
    ]
}

/// The 8-bit straight-alpha color nearest a premultiplied one. Alpha is at least 1: a palette
/// entry made from visible pixels stays visible.
fn straight([r, g, b, a]: Premultiplied) -> [u8; 4] {
    let alpha = (a * 255.0).round().clamp(1.0, 255.0);
    let unit = alpha / 255.0;
    let channel = |c: f32| ((c / unit).clamp(0.0, 1.0) * 255.0).round() as u8;
    [channel(r), channel(g), channel(b), alpha as u8]
}

fn distance(a: &Point, b: &Point) -> f32 {
    a.iter().zip(b).map(|(x, y)| (x - y) * (x - y)).sum()
}

/// A palette entry, and where the metric sees it.
#[derive(Clone, Copy)]
struct Entry {
    rgba: [u8; 4],
    point: Point,
}

impl Entry {
    fn new(rgba: [u8; 4]) -> Self {
        Self {
            rgba,
            point: point(rgba),
        }
    }
}

/// A color to cluster: one distinct color, or several merged.
#[derive(Clone, Copy)]
struct Sample {
    weight: f64,
    point: Point,
    premultiplied: Premultiplied,
}

/// The palette: the fully transparent entry first when some pixel is fully transparent, then
/// at most `size` colors in all.
fn palette(histogram: &Histogram, size: usize, stop: &impl enough::Stop) -> Option<Vec<Entry>> {
    let clear = histogram.has_clear.then(|| Entry::new([0, 0, 0, 0]));
    let room = size - usize::from(clear.is_some());
    let mut entries: Vec<Entry> = clear.into_iter().collect();
    if histogram.colors.len() <= room {
        entries.extend(histogram.colors.iter().map(|c| Entry::new(c.rgba)));
        return Some(entries);
    }
    let mut samples = samples(&histogram.colors);
    let centers = median_cut(&mut samples, room);
    stop.check().ok()?;
    let mut current = kmeans(&samples, &entries, centers, stop)?;
    samples.clear();
    // Merged colors can make two entries the same; one is enough.
    let mut seen = ColorMap::<()>::default();
    current.retain(|e| seen.insert(u32::from_le_bytes(e.rgba), ()).is_none());
    Some(current)
}

/// k-means from `centers`, with the `fixed` entries first and never moved.
fn kmeans(
    samples: &[Sample],
    fixed: &[Entry],
    mut centers: Vec<Premultiplied>,
    stop: &impl enough::Stop,
) -> Option<Vec<Entry>> {
    let n = fixed.len();
    let mut current: Vec<Entry> = fixed.to_vec();
    current.extend(centers.iter().map(|&c| Entry::new(straight(c))));
    let mut last_error = f64::INFINITY;
    for _ in 0..KMEANS_ROUNDS {
        let (sums, error) = assign(samples, &current);
        stop.check().ok()?;
        if error >= last_error * (1.0 - KMEANS_MIN_GAIN) {
            break;
        }
        last_error = error;
        for (center, sum) in centers.iter_mut().zip(&sums[n..]) {
            if sum.weight > 0.0 {
                *center = sum.mean();
            }
        }
        current.truncate(n);
        current.extend(centers.iter().map(|&c| Entry::new(straight(c))));
    }
    Some(current)
}

/// The colors to cluster: the distinct colors, or, when there are too many, the colors merged
/// by their high bits, fewer bits until they fit.
fn samples(colors: &[Color]) -> Vec<Sample> {
    let sample = |c: &Color| Sample {
        weight: c.weight,
        point: c.point,
        premultiplied: premultiplied(c.rgba),
    };
    if colors.len() <= MAX_CLUSTERED_COLORS {
        return colors.iter().map(sample).collect();
    }
    for dropped in 1..8 {
        let mut merged: ColorMap<Sum> = ColorMap::default();
        for c in colors {
            let key = u32::from_le_bytes(c.rgba.map(|v| v >> dropped));
            merged.entry(key).or_default().add(&sample(c));
        }
        if merged.len() <= MAX_CLUSTERED_COLORS || dropped == 7 {
            return merged.into_values().map(|s| s.sample()).collect();
        }
    }
    unreachable!("the last round returns")
}

/// A weighted sum of samples.
#[derive(Clone, Copy, Default)]
struct Sum {
    weight: f64,
    point: [f64; 6],
    premultiplied: [f64; 4],
}

impl Sum {
    fn add(&mut self, s: &Sample) {
        self.weight += s.weight;
        for (sum, v) in self.point.iter_mut().zip(s.point) {
            *sum += s.weight * f64::from(v);
        }
        for (sum, v) in self.premultiplied.iter_mut().zip(s.premultiplied) {
            *sum += s.weight * f64::from(v);
        }
    }

    fn merge(mut self, other: &Sum) -> Self {
        self.weight += other.weight;
        for (a, b) in self.point.iter_mut().zip(other.point) {
            *a += b;
        }
        for (a, b) in self.premultiplied.iter_mut().zip(other.premultiplied) {
            *a += b;
        }
        self
    }

    fn mean(&self) -> Premultiplied {
        self.premultiplied.map(|v| (v / self.weight) as f32)
    }

    fn sample(&self) -> Sample {
        Sample {
            weight: self.weight,
            point: self.point.map(|v| (v / self.weight) as f32),
            premultiplied: self.mean(),
        }
    }
}

/// Splits the samples into `count` boxes, each time the box with the largest weighted error
/// along the axis where it varies most, at the point that leaves the least error on that axis.
/// Returns each box's mean.
fn median_cut(samples: &mut [Sample], count: usize) -> Vec<Premultiplied> {
    /// A run of `samples`, and its weighted squared error on its widest axis.
    struct Box {
        start: usize,
        end: usize,
        axis: usize,
        error: f64,
    }
    let measure = |samples: &[Sample], start: usize, end: usize| -> Box {
        let run = &samples[start..end];
        let weight: f64 = run.iter().map(|s| s.weight).sum();
        let mut best = (0, -1.0);
        for axis in 0..6 {
            let mean = run
                .iter()
                .map(|s| s.weight * f64::from(s.point[axis]))
                .sum::<f64>()
                / weight;
            let error: f64 = run
                .iter()
                .map(|s| s.weight * (f64::from(s.point[axis]) - mean).powi(2))
                .sum();
            if error > best.1 {
                best = (axis, error);
            }
        }
        let error = if end - start > 1 { best.1 } else { -1.0 };
        Box {
            start,
            end,
            axis: best.0,
            error,
        }
    };
    let mut boxes = vec![measure(samples, 0, samples.len())];
    while boxes.len() < count {
        let Some((at, _)) = boxes
            .iter()
            .enumerate()
            .filter(|(_, b)| b.error > 0.0)
            .max_by(|a, b| a.1.error.total_cmp(&b.1.error))
        else {
            break;
        };
        let Box {
            start, end, axis, ..
        } = boxes.swap_remove(at);
        let run = &mut samples[start..end];
        run.sort_unstable_by(|a, b| a.point[axis].total_cmp(&b.point[axis]));
        let split = start + best_split(run, axis);
        boxes.push(measure(samples, start, split));
        boxes.push(measure(samples, split, end));
    }
    boxes
        .iter()
        .map(|b| {
            samples[b.start..b.end]
                .iter()
                .fold(Sum::default(), |mut sum, s| {
                    sum.add(s);
                    sum
                })
                .mean()
        })
        .collect()
}

/// Where to split a run sorted on `axis` so that the two parts' weighted squared errors on
/// that axis add up to the least: 1 to `run.len() - 1`.
fn best_split(run: &[Sample], axis: usize) -> usize {
    let total_w: f64 = run.iter().map(|s| s.weight).sum();
    let total_x: f64 = run
        .iter()
        .map(|s| s.weight * f64::from(s.point[axis]))
        .sum();
    let (mut w, mut x) = (0.0, 0.0);
    let mut best = (1, f64::NEG_INFINITY);
    for (i, s) in run[..run.len() - 1].iter().enumerate() {
        w += s.weight;
        x += s.weight * f64::from(s.point[axis]);
        // The error is the constant sum of squares minus this between-part term.
        let gain = x * x / w + (total_x - x).powi(2) / (total_w - w);
        if gain > best.1 {
            best = (i + 1, gain);
        }
    }
    best.0
}

/// Gives every sample to its nearest entry: per entry, the sum of its samples, and the total
/// weighted error.
fn assign(samples: &[Sample], entries: &[Entry]) -> (Vec<Sum>, f64) {
    let nearest = Nearest::new(entries);
    samples
        .par_chunks(4096)
        .map(|chunk| {
            let mut sums = vec![Sum::default(); entries.len()];
            let mut error = 0.0;
            for s in chunk {
                let (i, d) = nearest.find(&s.point, 0);
                sums[i].add(s);
                error += s.weight * f64::from(d);
            }
            (sums, error)
        })
        .reduce(
            || (vec![Sum::default(); entries.len()], 0.0),
            |(a, ea), (b, eb)| (a.iter().zip(&b).map(|(x, y)| x.merge(y)).collect(), ea + eb),
        )
}

/// Finds the palette entry nearest a point: the entries sorted on the first axis, searched
/// outward from the point's place until that axis alone is farther than the best found.
struct Nearest {
    /// (first axis, entry index), sorted.
    keys: Vec<(f32, usize)>,
    points: Vec<Point>,
}

impl Nearest {
    fn new(entries: &[Entry]) -> Self {
        let mut keys: Vec<(f32, usize)> = entries
            .iter()
            .enumerate()
            .map(|(i, e)| (e.point[0], i))
            .collect();
        keys.sort_by(|a, b| a.0.total_cmp(&b.0));
        Self {
            keys,
            points: entries.iter().map(|e| e.point).collect(),
        }
    }

    /// The nearest entry and its distance, starting from entry `guess`.
    fn find(&self, p: &Point, guess: usize) -> (usize, f32) {
        let mut best = (guess, distance(p, &self.points[guess]));
        let at = self.keys.partition_point(|k| k.0 < p[0]);
        for &(key, i) in &self.keys[at..] {
            if (key - p[0]).powi(2) >= best.1 {
                break;
            }
            let d = distance(p, &self.points[i]);
            if d < best.1 {
                best = (i, d);
            }
        }
        for &(key, i) in self.keys[..at].iter().rev() {
            if (key - p[0]).powi(2) >= best.1 {
                break;
            }
            let d = distance(p, &self.points[i]);
            if d < best.1 {
                best = (i, d);
            }
        }
        best
    }
}

/// The index of the fully transparent entry, which is first when there is one.
const CLEAR_INDEX: u8 = 0;

/// Every pixel mapped to the entry nearest its color. None when `stop` stopped it: it is
/// checked every [`STOP_ROWS`] rows, and as often while the colors are mapped.
fn plain(
    histogram: &Histogram,
    nearest: &Nearest,
    width: usize,
    stop: &impl enough::Stop,
) -> Option<Vec<u8>> {
    let between_checks = width * STOP_ROWS;
    let of_color: Vec<u8> = histogram
        .colors
        .par_chunks(between_checks)
        .map(|chunk| {
            stop.check().ok()?;
            Some(chunk.iter().map(|c| nearest.find(&c.point, 0).0 as u8))
        })
        .collect::<Option<Vec<_>>>()?
        .into_iter()
        .flatten()
        .collect();
    let rows = histogram
        .slots
        .par_chunks(between_checks)
        .map(|chunk| {
            stop.check().ok()?;
            Some(
                chunk
                    .iter()
                    .map(|&slot| match slot {
                        CLEAR => CLEAR_INDEX,
                        slot => of_color[slot as usize],
                    })
                    .collect::<Vec<u8>>(),
            )
        })
        .collect::<Option<Vec<_>>>()?;
    Some(rows.concat())
}

/// Rows of a pass over the pixels between two checks of `stop`.
const STOP_ROWS: usize = 32;

/// The most error a pixel takes from its neighbors, per axis of the metric's space (Oklab
/// lightness runs 0 to 1). A color no entry comes near, such as one outside the palette's
/// range, otherwise builds up an error that grows row by row and streaks into the next area.
const DITHER_LIMIT: f32 = 0.1;

/// Floyd–Steinberg error diffusion in the metric's space, in serpentine order. Fully
/// transparent pixels keep the transparent entry, and pass no error on or take any.
fn dithered(
    pixels: &[[u8; 4]],
    width: usize,
    histogram: &Histogram,
    nearest: &Nearest,
    stop: &impl enough::Stop,
) -> Option<Vec<u8>> {
    let mut indices = vec![0u8; pixels.len()];
    // Error carried into this row and the next, with a pixel of margin on each side.
    let mut this_row = vec![[0f32; 6]; width + 2];
    let mut next_row = vec![[0f32; 6]; width + 2];
    let mut guess = 0;
    for (y, row) in indices.chunks_exact_mut(width).enumerate() {
        if y % STOP_ROWS == 0 {
            stop.check().ok()?;
        }
        let slots = &histogram.slots[y * width..(y + 1) * width];
        let forward = y % 2 == 0;
        for step in 0..width {
            let x = if forward { step } else { width - 1 - step };
            let slot = slots[x];
            if slot == CLEAR {
                row[x] = CLEAR_INDEX;
                continue;
            }
            let carried = this_row[x + 1];
            let mut target = histogram.colors[slot as usize].point;
            for (t, e) in target.iter_mut().zip(carried) {
                *t += e.clamp(-DITHER_LIMIT, DITHER_LIMIT);
            }
            let (index, _) = nearest.find(&target, guess);
            guess = index;
            row[x] = index as u8;
            let shown = &nearest.points[index];
            let error: Point = std::array::from_fn(|i| target[i] - shown[i]);
            let (ahead, behind) = if forward { (x + 2, x) } else { (x, x + 2) };
            let spread = |cell: &mut Point, share: f32| {
                for (c, e) in cell.iter_mut().zip(error) {
                    *c += e * share;
                }
            };
            spread(&mut this_row[ahead], 7.0 / 16.0);
            spread(&mut next_row[behind], 3.0 / 16.0);
            spread(&mut next_row[x + 1], 5.0 / 16.0);
            spread(&mut next_row[ahead], 1.0 / 16.0);
        }
        std::mem::swap(&mut this_row, &mut next_row);
        next_row.fill([0.0; 6]);
    }
    Some(indices)
}

#[cfg(test)]
mod tests {
    use super::*;

    const RED: [u8; 4] = [255, 0, 0, 255];
    const BLUE: [u8; 4] = [0, 0, 255, 255];

    fn image(pixels: &[[u8; 4]]) -> Vec<u8> {
        pixels.concat()
    }

    fn run(rgba: &[u8], width: u32, size: u16, dither: bool) -> Quantized {
        let height = (rgba.len() / 4) as u32 / width;
        quantize(rgba, width, height, size, dither, &enough::Unstoppable).unwrap()
    }

    /// The pixel colors the quantized image shows.
    fn shown(q: &Quantized) -> Vec<[u8; 4]> {
        q.indices
            .iter()
            .map(|&i| q.palette[usize::from(i)])
            .collect()
    }

    /// A 64 × 64 image of many colors: a red–green gradient with blue noise, and, when
    /// `clear`, a fully transparent border and a band of every alpha.
    fn many_colors(clear: bool) -> Vec<u8> {
        let mut state = 0x2545_f491_u32;
        (0..64u32 * 64)
            .flat_map(|i| {
                let (x, y) = (i % 64, i / 64);
                state ^= state << 13;
                state ^= state >> 17;
                state ^= state << 5;
                let alpha = match (clear, x, y) {
                    (true, 0 | 63, _) | (true, _, 0 | 63) => 0,
                    (true, _, 1..8) => (x * 4) as u8,
                    _ => 255,
                };
                [(x * 4) as u8, (y * 4) as u8, state as u8, alpha]
            })
            .collect()
    }

    #[test]
    fn the_palette_has_at_most_the_asked_size() {
        for clear in [false, true] {
            for size in [2, 3, 16, 255, 256] {
                for dither in [false, true] {
                    let q = run(&many_colors(clear), 64, size, dither);

                    assert!(q.palette.len() <= usize::from(size), "{size}");
                    assert!(q.indices.iter().all(|&i| usize::from(i) < q.palette.len()));
                    assert_eq!(q.indices.len(), 64 * 64);
                }
            }
        }
    }

    #[test]
    fn fully_transparent_pixels_stay_fully_transparent() {
        let rgba = many_colors(true);
        for size in [2, 16, 256] {
            for dither in [false, true] {
                let q = run(&rgba, 64, size, dither);

                let clear: Vec<_> = q.palette.iter().filter(|c| c[3] == 0).collect();
                assert_eq!(clear, [&[0, 0, 0, 0]], "one fully transparent entry");
                for (pixel, shown) in rgba.as_chunks::<4>().0.iter().zip(shown(&q)) {
                    if pixel[3] == 0 {
                        assert_eq!(shown, [0, 0, 0, 0]);
                    }
                }
            }
        }
    }

    #[test]
    fn an_opaque_image_gets_an_opaque_palette() {
        for dither in [false, true] {
            let q = run(&many_colors(false), 64, 16, dither);

            assert!(q.palette.iter().all(|c| c[3] == 255));
        }
    }

    /// Without dithering every pixel of a color shows the same entry; with it, the same color
    /// shows several entries on a gradient.
    #[test]
    fn only_dithering_maps_one_color_to_several_entries() {
        // A horizontal gray gradient, the same in every row.
        let rgba: Vec<u8> = (0..64u32 * 16)
            .flat_map(|i| {
                let v = (i % 64 * 4) as u8;
                [v, v, v, 255]
            })
            .collect();
        let entries_of_column = |q: &Quantized, x: usize| {
            let mut seen: Vec<u8> = (0..16).map(|y| q.indices[y * 64 + x]).collect();
            seen.sort();
            seen.dedup();
            seen.len()
        };

        let plain = run(&rgba, 64, 4, false);
        let dithered = run(&rgba, 64, 4, true);

        assert!((0..64).all(|x| entries_of_column(&plain, x) == 1));
        assert!((0..64).any(|x| entries_of_column(&dithered, x) > 1));
    }

    /// A stop that has already stopped.
    struct Stopped;

    impl enough::Stop for Stopped {
        fn check(&self) -> Result<(), enough::StopReason> {
            Err(enough::StopReason::Cancelled)
        }
    }

    /// A stop that stops from its `n`th check on, counting from 1.
    struct StopsAt(std::sync::atomic::AtomicUsize);

    impl enough::Stop for StopsAt {
        fn check(&self) -> Result<(), enough::StopReason> {
            match self.0.fetch_sub(1, std::sync::atomic::Ordering::SeqCst) {
                0 | 1 => Err(enough::StopReason::Cancelled),
                _ => Ok(()),
            }
        }
    }

    /// Stopped at its last check, while dithering the last rows.
    #[test]
    fn a_stop_during_the_run_ends_it_at_the_next_check() {
        let rgba = many_colors(true);
        let all = StopsAt(std::sync::atomic::AtomicUsize::new(usize::MAX));
        quantize(&rgba, 64, 64, 16, true, &all).unwrap();
        let made = usize::MAX - all.0.into_inner();

        let stop = StopsAt(std::sync::atomic::AtomicUsize::new(made));

        assert!(made > 2, "checks while it runs");
        assert_eq!(quantize(&rgba, 64, 64, 16, true, &stop), None);
    }

    #[test]
    fn a_stopped_quantization_returns_nothing() {
        for dither in [false, true] {
            let rgba = many_colors(true);
            assert_eq!(quantize(&rgba, 64, 64, 16, dither, &Stopped), None);
        }
    }

    /// The engine's real stop, a cancellable [`Deadline`], cancelled through its
    /// [`Cancellation`] just before check number `cancel_at` (counting from 1). Counts the
    /// checks from the cancel on.
    struct CancelsAt {
        deadline: crate::budget::Deadline,
        cancellation: std::sync::Arc<crate::Cancellation>,
        cancel_at: usize,
        checks: std::sync::atomic::AtomicUsize,
        after_cancel: std::sync::atomic::AtomicUsize,
    }

    impl CancelsAt {
        fn new(cancel_at: usize) -> Self {
            let cancellation = crate::Cancellation::new();
            Self {
                deadline: crate::budget::Deadline::cancellable(
                    None,
                    std::sync::Arc::clone(&cancellation),
                ),
                cancellation,
                cancel_at,
                checks: Default::default(),
                after_cancel: Default::default(),
            }
        }
    }

    impl enough::Stop for CancelsAt {
        fn check(&self) -> Result<(), enough::StopReason> {
            use std::sync::atomic::Ordering::SeqCst;
            if self.checks.fetch_add(1, SeqCst) + 1 == self.cancel_at {
                self.cancellation.cancel();
            }
            if self.deadline.cancelled() {
                self.after_cancel.fetch_add(1, SeqCst);
            }
            self.deadline.check()
        }
    }

    /// A cancel of the search (#184) stops a run halfway through at the very next check: the
    /// engine's own cancellation, read through the search's deadline, with no budget to run out.
    #[test]
    fn a_cancel_of_the_search_stops_a_run_at_its_next_check() {
        let rgba = many_colors(true);
        for dither in [false, true] {
            let all = CancelsAt::new(usize::MAX);
            quantize(&rgba, 64, 64, 16, dither, &all).unwrap();
            let made = all.checks.into_inner();
            assert!(made > 2, "checks while it runs");

            let stop = CancelsAt::new(made / 2);

            assert_eq!(quantize(&rgba, 64, 64, 16, dither, &stop), None);
            assert_eq!(stop.after_cancel.into_inner(), 1, "checks after the cancel");
            assert!(stop.deadline.cut_short(), "the search is out of time");
        }
    }

    /// Counts its checks and never stops.
    struct Counting(std::sync::atomic::AtomicUsize);

    impl enough::Stop for Counting {
        fn check(&self) -> Result<(), enough::StopReason> {
            self.0.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            Ok(())
        }
    }

    /// A cancel on a large image does not wait for a whole pass: the masking, the histogram
    /// and the plain mapping each check `stop` every few rows.
    #[test]
    fn every_pass_over_the_pixels_checks_the_stop_every_few_rows() {
        let height = 32 * STOP_ROWS;
        // One color: no palette to cluster, so only the passes over the pixels check.
        let rgba = image(&vec![RED; 8 * height]);
        let checks = Counting(std::sync::atomic::AtomicUsize::new(0));

        quantize(&rgba, 8, height as u32, 16, false, &checks).unwrap();

        assert!(
            checks.0.into_inner() >= 3 * 32,
            "checks in each of the 3 passes"
        );
    }

    #[test]
    fn an_empty_image_returns_nothing() {
        for (width, height) in [(0, 0), (0, 5), (5, 0)] {
            for dither in [false, true] {
                assert_eq!(
                    quantize(&[], width, height, 16, dither, &enough::Unstoppable),
                    None,
                    "{width} × {height}"
                );
            }
        }
    }

    /// A color the palette cannot reach (a white band, lighter than both entries) must not
    /// build up an error that the dithering then carries far into the next area: the dark
    /// pixels right of the band soon show the dark entry again.
    #[test]
    fn dithering_an_unreachable_color_does_not_streak_into_the_next_area() {
        const WHITE: [u8; 4] = [255, 255, 255, 255];
        const DARK: [u8; 4] = [100, 100, 100, 255];
        let (width, height) = (96, 48);
        let pixels: Vec<[u8; 4]> = (0..width * height)
            .map(|i| if i % width < 16 { WHITE } else { DARK })
            .collect();
        let histogram = Histogram::new(&pixels, width, &enough::Unstoppable).unwrap();
        let nearest = Nearest::new(&[Entry::new(DARK), Entry::new([140, 140, 140, 255])]);

        let indices = dithered(&pixels, width, &histogram, &nearest, &enough::Unstoppable).unwrap();

        let streaked = (0..height)
            .flat_map(|y| (20..width).map(move |x| y * width + x))
            .filter(|&i| indices[i] != 0)
            .count();
        assert_eq!(streaked, 0, "dark pixels shown light");
    }

    #[test]
    fn a_two_color_image_comes_back_exactly() {
        let pixels = [RED, BLUE, BLUE, RED, RED, RED];
        for dither in [false, true] {
            let q = run(&image(&pixels), 3, 2, dither);

            assert_eq!(q.palette.len(), 2);
            assert_eq!(shown(&q), pixels);
        }
    }
}
