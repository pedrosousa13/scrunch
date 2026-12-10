//! Fit under (#121): the best result at or under a byte limit, in the input's format. First the
//! preset's own result; then lower quality; then, only when the lowest quality is still too
//! large, smaller sizes, in steps, each at the best quality that fits.

use zune_jpeg::zune_core::colorspace::ColorSpace;

use crate::budget::Deadline;
use crate::jpeg_encode::{Image, JpegEncoder, encode};
use crate::resize::{lanczos, plain_png, rgb_of};
use crate::{
    DecodedImage, EngineError, FitOutcome, FitResult, ImageFormat, OptimizeOptions, SMALLEST_SCORE,
    decode_png, input_format, jpeg, metadata, optimize_cancellable, png_search, rgb_to_rgba,
};

/// A downscale stops before either side gets shorter than this: below it, nothing is left to
/// see, and the limit counts as out of reach.
const MIN_SIDE: u32 = 16;
/// The factor each downscale step multiplies the sides by: the square root of how far the last
/// step's smallest output was over the limit, a little less, but never a bigger step than
/// halving the sides ([`BIGGEST_STEP`]) nor a smaller one than taking a tenth off
/// ([`SMALLEST_STEP`]).
const BIGGEST_STEP: f64 = 0.5;
const SMALLEST_STEP: f64 = 0.9;

/// See [`crate::fit_under`].
pub(crate) fn fit(
    input: Vec<u8>,
    max_bytes: u64,
    options: OptimizeOptions,
    deadline: &Deadline,
) -> Result<FitResult, EngineError> {
    let limit = usize::try_from(max_bytes).unwrap_or(usize::MAX);
    let format = input_format(&input)?;
    if deadline.cancelled() {
        return Ok(stays(input, FitOutcome::Cancelled));
    }
    // The preset's own result first: when it fits, it is the best quality that does. An input
    // already under the limit gets it too, as the run that shrank the input did.
    let preset = optimize_cancellable(input.clone(), options.clone(), deadline.cancellation())?;
    if deadline.cancelled() {
        return Ok(stays(input, FitOutcome::Cancelled));
    }
    if preset.report.changed && preset.bytes.len() <= limit {
        return Ok(fitted(preset.bytes, false));
    }
    if input.len() <= limit {
        return Ok(stays(input, FitOutcome::UnderLimit));
    }
    // Lower quality or a smaller size would take an HDR image's HDR.
    if metadata::is_hdr(format, &input) {
        return Ok(stays(input, FitOutcome::DoesNotFit));
    }
    let stripped = metadata::strip(format, &input, options.metadata)?;
    let source = stripped.as_deref().unwrap_or(&input);
    let found = match format {
        ImageFormat::Png => fit_png(source, limit, &options, deadline)?,
        ImageFormat::Jpeg => fit_jpeg(source, limit, &options, deadline)?,
        ImageFormat::WebP | ImageFormat::Avif | ImageFormat::Gif => {
            return Err(EngineError::UnsupportedFormat);
        }
    };
    Ok(match found {
        _ if deadline.cancelled() => stays(input, FitOutcome::Cancelled),
        Some((bytes, downscaled)) => fitted(bytes, downscaled),
        None => stays(input, FitOutcome::DoesNotFit),
    })
}

fn stays(input: Vec<u8>, outcome: FitOutcome) -> FitResult {
    FitResult {
        bytes: input,
        outcome,
    }
}

fn fitted(bytes: Vec<u8>, downscaled: bool) -> FitResult {
    FitResult {
        bytes,
        outcome: FitOutcome::Fitted { downscaled },
    }
}

/// What one size gave: the best output that fits, or the size of the smallest output made,
/// which did not fit. A search that makes nothing returns no `AtSize` at all.
enum AtSize {
    Fits(Vec<u8>),
    TooLarge(usize),
}

/// Steps the size down from `width` × `height` until `at` fits at that size, from the smallest
/// output at full size, `smallest`. Returns the output and true, or None when the next step
/// would make a side shorter than [`MIN_SIDE`], or the search was cancelled.
fn downscale_until_fits(
    width: u32,
    height: u32,
    limit: usize,
    mut smallest: usize,
    deadline: &Deadline,
    mut at: impl FnMut(u32, u32) -> Option<AtSize>,
) -> Option<(Vec<u8>, bool)> {
    let mut scale = 1.0;
    loop {
        let step =
            ((limit as f64 / smallest as f64).sqrt() * 0.95).clamp(BIGGEST_STEP, SMALLEST_STEP);
        scale *= step;
        let (w, h) = (
            (f64::from(width) * scale).round() as u32,
            (f64::from(height) * scale).round() as u32,
        );
        if w.min(h) < MIN_SIDE || deadline.cancelled() {
            return None;
        }
        match at(w, h)? {
            AtSize::Fits(bytes) => return Some((bytes, true)),
            AtSize::TooLarge(size) => smallest = size,
        }
    }
}

/// A JPEG: the highest encoder quality that fits, at full size, then at smaller sizes. CMYK
/// and YCCK are not encoded again (as in [`jpeg::optimize`]), so they do not fit.
fn fit_jpeg(
    source: &[u8],
    limit: usize,
    options: &OptimizeOptions,
    deadline: &Deadline,
) -> Result<Option<(Vec<u8>, bool)>, EngineError> {
    let decoded = jpeg::decode_jpeg(source)?;
    let gray = match decoded.input_colorspace {
        ColorSpace::Luma => true,
        ColorSpace::YCbCr | ColorSpace::RGB => false,
        _ => return Ok(None),
    };
    let segments = metadata::jpeg_metadata_segments(source);
    let encoder = JpegEncoder::new(options.pure_rust_jpeg);
    // The encoder takes one channel for a gray image.
    let samples = |rgb: Vec<u8>| -> Vec<u8> {
        if gray {
            rgb.iter().step_by(3).copied().collect()
        } else {
            rgb
        }
    };
    let image = DecodedImage {
        width: decoded.width,
        height: decoded.height,
        rgba: rgb_to_rgba(&decoded.rgb),
    };
    let pixels = samples(decoded.rgb);
    let (width, height) = (image.width, image.height);
    let best = |pixels: &[u8], w: u32, h: u32| {
        let image = Image {
            pixels,
            width: w,
            height: h,
            gray,
        };
        highest_quality_that_fits(limit, deadline, |quality| {
            encode(&image, quality, &segments, encoder, deadline).ok()
        })
    };
    let smallest = match best(&pixels, width, height) {
        None => return Ok(None),
        Some(AtSize::Fits(bytes)) => return Ok(Some((bytes, false))),
        Some(AtSize::TooLarge(size)) => size,
    };
    Ok(downscale_until_fits(
        width,
        height,
        limit,
        smallest,
        deadline,
        |w, h| best(&samples(rgb_of(&lanczos(&image, w, h).rgba)), w, h),
    ))
}

/// Bisects the encoder qualities for the highest whose output fits; lower quality means a
/// smaller file. None when an encode fails or the search is cancelled.
fn highest_quality_that_fits(
    limit: usize,
    deadline: &Deadline,
    encode: impl Fn(u8) -> Option<Vec<u8>>,
) -> Option<AtSize> {
    let lowest = encode(jpeg::QUALITY_MIN)?;
    if lowest.len() > limit {
        return Some(AtSize::TooLarge(lowest.len()));
    }
    // Invariant: `lo` fits, with output `best`; nothing from `hi` up is known to fit.
    let (mut lo, mut hi, mut best) = (jpeg::QUALITY_MIN, jpeg::QUALITY_MAX + 1, lowest);
    while hi - lo > 1 {
        if deadline.cancelled() {
            return None;
        }
        let mid = lo + (hi - lo) / 2;
        let bytes = encode(mid)?;
        if bytes.len() <= limit {
            (lo, best) = (mid, bytes);
        } else {
            hi = mid;
        }
    }
    Some(AtSize::Fits(best))
}

/// A PNG: the lossy search at Smallest, at full size, then at smaller sizes. The output that
/// fits with the highest score wins. An animated PNG is not downscaled: only its first frame
/// would stay.
fn fit_png(
    source: &[u8],
    limit: usize,
    options: &OptimizeOptions,
    deadline: &Deadline,
) -> Result<Option<(Vec<u8>, bool)>, EngineError> {
    let search = |png: &[u8]| -> Result<AtSize, EngineError> {
        let found = png_search::optimize(
            png,
            Some(SMALLEST_SCORE),
            options.pure_rust_png,
            options.own_png_quantizer,
            deadline,
        )?;
        let best = found
            .candidates
            .iter()
            .filter(|c| c.bytes.len() <= limit)
            .max_by(|a, b| a.score.total_cmp(&b.score));
        Ok(match best {
            Some(best) => AtSize::Fits(best.bytes.clone()),
            None => AtSize::TooLarge(
                found
                    .candidates
                    .iter()
                    .map(|c| c.bytes.len())
                    .chain([png.len()])
                    .min()
                    .unwrap_or(png.len()),
            ),
        })
    };
    let smallest = match search(source)? {
        AtSize::Fits(bytes) => return Ok(Some((bytes, false))),
        AtSize::TooLarge(size) => size,
    };
    let (decoded, facts) = decode_png(source)?;
    if facts.animated {
        return Ok(None);
    }
    let (width, height) = (decoded.width, decoded.height);
    let mut failed = None;
    let found = downscale_until_fits(width, height, limit, smallest, deadline, |w, h| {
        // With the source's color profile and the metadata the policy keeps.
        let result = plain_png(source, lanczos(&decoded, w, h)).and_then(|png| search(&png));
        match result {
            Ok(at) => Some(at),
            Err(error) => {
                failed = Some(error);
                None
            }
        }
    });
    match failed {
        Some(error) => Err(error),
        None => Ok(found),
    }
}
