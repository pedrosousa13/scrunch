//! PNG: lossless recompression with oxipng, and lossy palette quantization with quantette
//! searched for the smallest palette that meets the quality target.

use std::time::Duration;

use quantette::deps::palette::Srgb;
use quantette::dither::FloydSteinberg;
use quantette::{ImageRef, PaletteSize, Pipeline, QuantizeMethod};

use crate::budget::{Deadline, timed};
use crate::score::Scorer;
use crate::{Candidate, DecodedImage, EngineError, PngFacts, Search, content, decode_png};

/// oxipng preset for every output. Level 2 is oxipng's default balance of size and speed.
const OXIPNG_LEVEL: u8 = 2;

/// libdeflate levels oxipng compresses with under a time budget, fastest first, each with how
/// much longer it takes than the one before. oxipng checks its timeout only between trials, and
/// its last compression is one long call: level 11 (the default at oxipng level 2) on a 2880 × 1800
/// screenshot takes about 3 s on an M3 Pro, level 5 under 0.2 s. So under a budget, compress at
/// level 5 first, then at the next level only while the estimate fits. Ratios measured on the
/// fixture set, rounded up.
const DEFLATE_LADDER: [(u8, u32); 3] = [(5, 1), (8, 3), (11, 6)];

/// The fast tier (#28): oxipng's fastest preset at libdeflate level 3. On a 2880 × 1800
/// screenshot on an M3 Pro this takes about 100 ms after the 30 ms decode, inside the 150 ms
/// budget for the first result. Higher levels gain a few percent and cost the margin.
const FAST_OXIPNG_LEVEL: u8 = 0;
const FAST_DEFLATE_LEVEL: u8 = 3;

/// Palette sizes the search tries, smallest first. Bigger palettes score higher; the search
/// looks for the smallest one that still meets the target.
const PALETTE_SIZES: [u16; 12] = [2, 4, 8, 16, 24, 32, 48, 64, 96, 128, 192, 256];

/// Returns every candidate found within the budget; the caller keeps the smallest.
///
/// The pure-Rust decoder reads the whole input once. Only then does oxipng see the bytes, on
/// its own thread, while this thread searches palettes on the decoded pixels; the slower of
/// the two sets the time.
pub(crate) fn optimize(
    input: &[u8],
    target: Option<f64>,
    deadline: &Deadline,
) -> Result<Search, EngineError> {
    let (decoded, facts) = decode_png(input)?;
    let content = content::classify(&decoded.rgba, 4, decoded.width, decoded.height);
    let (lossless, lossy) = std::thread::scope(|scope| {
        let lossless = scope.spawn(|| lossless(input, deadline));
        let lossy = target.map(|target| lossy(input, decoded, &facts, target, deadline));
        let lossless = lossless
            .join()
            .unwrap_or_else(|panic| std::panic::resume_unwind(panic));
        (lossless, lossy)
    });
    let mut search = Search {
        content: Some(content),
        ..Search::default()
    };
    for result in [lossless, lossy.unwrap_or(Ok(None))] {
        match result {
            Ok(candidate) => search.candidates.extend(candidate),
            Err(EncodeFailed) => search.encode_failed = true,
        }
    }
    Ok(search)
}

/// The fast tier: one fast oxipng compression, lossless, with no quality search. Like
/// [`optimize`], oxipng only sees bytes the pure-Rust decoder accepted.
pub(crate) fn fast(input: &[u8]) -> Result<Search, EngineError> {
    decode_png(input)?;
    let mut opts = oxipng::Options::from_preset(FAST_OXIPNG_LEVEL);
    opts.deflater = oxipng::Deflater::Libdeflater {
        compression: FAST_DEFLATE_LEVEL,
    };
    let mut search = Search::default();
    match oxipng::optimize_from_memory(input, &opts) {
        Ok(bytes) => search.candidates.push(Candidate {
            bytes,
            score: 100.0,
        }),
        Err(_) => search.encode_failed = true,
    }
    Ok(search)
}

/// oxipng or quantette failed on input the decoder accepted.
struct EncodeFailed;

/// oxipng on the input, pixel-identical. Ok(None) when the budget allowed no compression.
fn lossless(input: &[u8], deadline: &Deadline) -> Result<Option<Candidate>, EncodeFailed> {
    let bytes = compress(deadline, |opts| {
        oxipng::optimize_from_memory(input, opts).ok()
    })?;
    Ok(bytes.map(|bytes| Candidate {
        bytes,
        score: 100.0,
    }))
}

/// Runs oxipng through `run` at its level 2. With no budget, once. Under a budget, up the
/// deflate ladder while the next level is expected to fit, keeping the smallest output.
/// Ok(None) when the budget allowed no run; Err when a run failed and none succeeded.
fn compress(
    deadline: &Deadline,
    run: impl Fn(&oxipng::Options) -> Option<Vec<u8>>,
) -> Result<Option<Vec<u8>>, EncodeFailed> {
    let mut opts = oxipng::Options::from_preset(OXIPNG_LEVEL);
    if deadline.remaining().is_none() {
        return run(&opts).map(Some).ok_or(EncodeFailed);
    }
    let mut best: Option<Vec<u8>> = None;
    let mut failed = false;
    let mut last = Duration::ZERO;
    for (level, ratio) in DEFLATE_LADDER {
        if !deadline.allows(last * ratio) {
            break;
        }
        opts.deflater = oxipng::Deflater::Libdeflater { compression: level };
        opts.timeout = deadline.remaining();
        let (output, elapsed) = timed(|| run(&opts));
        last = elapsed;
        match output {
            Some(output) if best.as_ref().is_none_or(|b| output.len() < b.len()) => {
                best = Some(output)
            }
            Some(_) => {}
            None => failed = true,
        }
    }
    if best.is_none() && failed {
        return Err(EncodeFailed);
    }
    Ok(best)
}

/// A quantized image: palette and one index per pixel.
struct Quantized {
    palette: Vec<Srgb<u8>>,
    indices: Vec<u8>,
}

/// What every palette trial works on: the input's pixels and the metric's reference side.
struct Trials {
    pixels: Vec<Srgb<u8>>,
    width: u32,
    height: u32,
    scorer: Scorer,
}

impl Trials {
    /// None when the image is not eligible (animated, more than 8 bits per channel, or not
    /// opaque: quantette has no alpha), or the budget ran out.
    fn new(decoded: DecodedImage, facts: &PngFacts, deadline: &Deadline) -> Option<Self> {
        if facts.animated || facts.sixteen_bit {
            return None;
        }
        if decoded.rgba.as_chunks::<4>().0.iter().any(|p| p[3] != 255) {
            return None;
        }
        let (width, height) = (decoded.width, decoded.height);
        let pixels: Vec<Srgb<u8>> = decoded
            .rgba
            .as_chunks::<4>()
            .0
            .iter()
            .map(|p| Srgb::new(p[0], p[1], p[2]))
            .collect();
        drop(decoded);
        let scorer = Scorer::new(&pixels, width, height, deadline)?;
        ImageRef::new(width, height, &pixels).ok()?;
        Some(Self {
            pixels,
            width,
            height,
            scorer,
        })
    }

    /// Quantizes to `size` colors and scores the result. Ok(None) when the budget stopped the
    /// metric; quantette failing is an encode failure.
    fn run(
        &self,
        size: u16,
        dither: bool,
        deadline: &Deadline,
    ) -> Result<Option<(f64, Quantized)>, EncodeFailed> {
        // Checked in `new`, so this does not fail.
        let image =
            ImageRef::new(self.width, self.height, &self.pixels).map_err(|_| EncodeFailed)?;
        let quantized = quantize(image, size, dither).ok_or(EncodeFailed)?;
        let rgb: Vec<Srgb<u8>> = quantized
            .indices
            .iter()
            .map(|&i| quantized.palette[usize::from(i)])
            .collect();
        Ok(self
            .scorer
            .score(&rgb, deadline)
            .map(|score| (score, quantized)))
    }
}

/// Searches palette sizes for the smallest one that meets `target`, then encodes it.
///
/// Two families of trials, without and then with Floyd–Steinberg dithering. Without dithering
/// is tried first because it compresses much better (flat UI areas stay flat); dithering
/// scores higher on gradients and photos, so it is the fallback when no plain palette passes.
/// In each family, 256 colors is tried first: when that fails, no smaller palette passes, so
/// the family costs one trial. Otherwise a binary search finds the smallest passing size.
///
/// Returns Ok(None) when the image is not eligible (see [`Trials::new`]), nothing passes, or
/// the budget ran out.
fn lossy(
    input: &[u8],
    decoded: DecodedImage,
    facts: &PngFacts,
    target: f64,
    deadline: &Deadline,
) -> Result<Option<Candidate>, EncodeFailed> {
    let Some(trials) = Trials::new(decoded, facts, deadline) else {
        return Ok(None);
    };

    // None when the budget ran out.
    let mut trial_time = Duration::ZERO;
    let mut trial = |size: u16, dither: bool| -> Result<Option<(f64, Quantized)>, EncodeFailed> {
        if !deadline.allows(trial_time) {
            return Ok(None);
        }
        let (result, elapsed) = timed(|| trials.run(size, dither, deadline));
        trial_time = elapsed;
        result
    };

    let mut best = None;
    for dither in [false, true] {
        let top = PALETTE_SIZES.len() - 1;
        let Some((score, quantized)) = trial(PALETTE_SIZES[top], dither)? else {
            break;
        };
        if score < target {
            continue;
        }
        best = Some((score, quantized));
        // Invariant: PALETTE_SIZES[hi] passes; every size below lo is known or assumed to fail.
        let (mut lo, mut hi) = (0, top);
        while lo < hi {
            let mid = (lo + hi) / 2;
            let Some((score, quantized)) = trial(PALETTE_SIZES[mid], dither)? else {
                break;
            };
            if score >= target {
                hi = mid;
                best = Some((score, quantized));
            } else {
                lo = mid + 1;
            }
        }
        break;
    }

    let Some((score, quantized)) = best else {
        return Ok(None);
    };
    let bytes = encode(input, trials.width, trials.height, quantized, deadline)?;
    Ok(bytes.map(|bytes| Candidate { bytes, score }))
}

/// One trial of the lossy search at a fixed palette size, outside the search: the PNG the search
/// would write and its score. For the calibration benchmark (#29), not for the app. None when
/// the input is not eligible for the lossy search or a step fails.
pub fn palette_trial(input: &[u8], size: u16, dither: bool) -> Option<Candidate> {
    let (decoded, facts) = decode_png(input).ok()?;
    let deadline = Deadline::new(None);
    let trials = Trials::new(decoded, &facts, &deadline)?;
    let (score, quantized) = trials.run(size, dither, &deadline).ok()??;
    let bytes = encode(input, trials.width, trials.height, quantized, &deadline).ok()??;
    Some(Candidate { bytes, score })
}

fn quantize(image: ImageRef<'_, Srgb<u8>>, size: u16, dither: bool) -> Option<Quantized> {
    let pipeline = Pipeline::new()
        .palette_size(PaletteSize::try_from(size).ok()?)
        .quantize_method(QuantizeMethod::kmeans())
        .ditherer(dither.then(FloydSteinberg::new))
        .parallel(true);
    let (palette, indices) = pipeline
        .input_image(image)
        .output_srgb8_indexed_image()
        .into_parts();
    Some(Quantized { palette, indices })
}

/// Encodes the palette image with oxipng, carrying over the input's color and density chunks
/// (iCCP, sRGB, gAMA, cHRM, pHYs and the like), so it shows with the same colors and size.
fn encode(
    input: &[u8],
    width: u32,
    height: u32,
    quantized: Quantized,
    deadline: &Deadline,
) -> Result<Option<Vec<u8>>, EncodeFailed> {
    let palette = quantized
        .palette
        .iter()
        .map(|c| oxipng::RGBA8::new(c.red, c.green, c.blue, 255))
        .collect();
    let mut raw = oxipng::RawImage::new(
        width,
        height,
        oxipng::ColorType::Indexed { palette },
        oxipng::BitDepth::Eight,
        quantized.indices,
    )
    .map_err(|_| EncodeFailed)?;
    for (name, data) in ancillary_chunks(input) {
        raw.add_png_chunk(name, data);
    }
    compress(deadline, |opts| raw.create_optimized_png(opts).ok())
}

/// Ancillary chunks that still describe the image after quantization. Drops chunks tied to the
/// old color type or palette (tRNS, bKGD, hIST, sBIT, sPLT) and animation chunks. Only called on
/// input the pure-Rust decoder accepted; every length is still checked.
fn ancillary_chunks(input: &[u8]) -> Vec<([u8; 4], Vec<u8>)> {
    const DROP: [&[u8; 4]; 8] = [
        b"tRNS", b"bKGD", b"hIST", b"sBIT", b"sPLT", b"acTL", b"fcTL", b"fdAT",
    ];
    let mut chunks = Vec::new();
    let mut rest = input.get(8..).unwrap_or_default();
    while rest.len() >= 12 {
        let len = u32::from_be_bytes([rest[0], rest[1], rest[2], rest[3]]) as usize;
        let name = [rest[4], rest[5], rest[6], rest[7]];
        let Some(data) = rest.get(8..8 + len) else {
            break;
        };
        if &name == b"IEND" {
            break;
        }
        let ancillary = name[0].is_ascii_lowercase();
        if ancillary && !DROP.contains(&&name) {
            chunks.push((name, data.to_vec()));
        }
        rest = rest.get(12 + len..).unwrap_or_default();
    }
    chunks
}
