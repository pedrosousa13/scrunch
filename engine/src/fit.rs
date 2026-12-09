//! Fit under (#121): the best result at or under a byte limit, in the input's format. First the
//! preset's own result; then lower quality; then, only when the lowest quality is still too
//! large, smaller sizes, in steps, each at the best quality that fits.

use std::borrow::Cow;

use zune_jpeg::zune_core::colorspace::ColorSpace;

use crate::budget::Deadline;
use crate::jpeg_encode::{Image, JpegEncoder, encode};
use crate::{
    EngineError, FitOutcome, FitResult, ImageFormat, OptimizeOptions, SMALLEST_SCORE, decode_png,
    input_format, jpeg, metadata, optimize_cancellable, png_search,
};

/// A downscale stops before either side gets shorter than this: below it, nothing is left to
/// see, and the limit counts as out of reach.
const MIN_SIDE: u32 = 16;
/// Each downscale step scales the sides by at most this, and at least by [`MAX_STEP`]: by the
/// square root of how far the last step's smallest output was over the limit, a little less.
const MIN_STEP: f64 = 0.5;
const MAX_STEP: f64 = 0.9;

/// See [`crate::fit_under`].
pub(crate) fn fit(
    input: Vec<u8>,
    max_bytes: u64,
    options: OptimizeOptions,
    deadline: &Deadline,
) -> Result<FitResult, EngineError> {
    let limit = usize::try_from(max_bytes).unwrap_or(usize::MAX);
    if input.len() <= limit {
        return Ok(stays(input, FitOutcome::UnderLimit));
    }
    let format = input_format(&input)?;
    if deadline.cancelled() {
        return Ok(stays(input, FitOutcome::Cancelled));
    }
    // The preset's own result first: when it fits, it is the best quality that does.
    let preset = optimize_cancellable(input.clone(), options.clone(), deadline.cancellation())?;
    if deadline.cancelled() {
        return Ok(stays(input, FitOutcome::Cancelled));
    }
    if preset.report.changed && preset.bytes.len() <= limit {
        return Ok(fitted(preset.bytes, false));
    }
    // Lower quality or a smaller size would take an HDR image's HDR.
    if metadata::is_hdr(format, &input) {
        return Ok(stays(input, FitOutcome::DoesNotFit));
    }
    let stripped = metadata::strip(format, &input, options.metadata)?;
    let source = stripped.as_deref().unwrap_or(&input);
    let found = match format {
        ImageFormat::Png => fit_png(source, limit, &options, deadline)?,
        _ => fit_jpeg(source, limit, &options, deadline)?,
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
/// which did not fit; None when nothing could be made.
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
        let step = ((limit as f64 / smallest as f64).sqrt() * 0.95).clamp(MIN_STEP, MAX_STEP);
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
    let pixels: Vec<u8> = if gray {
        decoded.rgb.iter().step_by(3).copied().collect()
    } else {
        decoded.rgb
    };
    let channels = if gray { 1 } else { 3 };
    let (width, height) = (decoded.width, decoded.height);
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
        |w, h| best(&downscale(&pixels, width, height, channels, w, h), w, h),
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
        let rgba = downscale(&decoded.rgba, width, height, 4, w, h);
        let result = encode_png(
            &rgba,
            w,
            h,
            facts.icc_profile.as_deref(),
            facts.exif.as_deref(),
        )
        .and_then(|png| search(&png));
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

/// RGBA8 pixels as a quickly compressed PNG, with the color profile and the EXIF block (for the
/// orientation) of the image they come from; the PNG search compresses it properly.
fn encode_png(
    rgba: &[u8],
    width: u32,
    height: u32,
    icc_profile: Option<&[u8]>,
    exif: Option<&[u8]>,
) -> Result<Vec<u8>, EngineError> {
    let failed = |_| EngineError::CannotConvert {
        reason: "the PNG encoder failed".into(),
    };
    let mut info = png::Info::with_size(width, height);
    info.color_type = png::ColorType::Rgba;
    info.bit_depth = png::BitDepth::Eight;
    info.icc_profile = icc_profile.map(Cow::Borrowed);
    info.exif_metadata = exif.map(Cow::Borrowed);
    let mut out = Vec::new();
    {
        let mut encoder = png::Encoder::with_info(&mut out, info).map_err(failed)?;
        encoder.set_compression(png::Compression::Fast);
        let mut writer = encoder.write_header().map_err(failed)?;
        writer.write_image_data(rgba).map_err(failed)?;
    }
    Ok(out)
}

/// Downscales 8-bit pixels with `channels` channels (1, 3, or 4 with alpha last) to `to_width` ×
/// `to_height`, each no larger than the input's: each output pixel is the average of the input
/// area it covers, weighted by how much of each input pixel it covers. With alpha, colors are
/// weighted by it too, so transparent pixels lend no color to their neighbors. One output row
/// at a time, so it needs little memory beside the output.
pub(crate) fn downscale(
    pixels: &[u8],
    width: u32,
    height: u32,
    channels: usize,
    to_width: u32,
    to_height: u32,
) -> Vec<u8> {
    let (width, height) = (width as usize, height as usize);
    let (to_width, to_height) = (to_width as usize, to_height as usize);
    let columns = spans(width, to_width);
    let alpha = channels == 4;
    let mut out = Vec::with_capacity(to_width * to_height * channels);
    // One output row's sums: per channel, colors premultiplied by alpha when there is one.
    let mut sums = vec![0f32; to_width * channels];
    for (first_row, row_weights) in spans(height, to_height) {
        sums.fill(0.0);
        for (dy, &wy) in row_weights.iter().enumerate() {
            let row = &pixels[(first_row + dy) * width * channels..][..width * channels];
            for (x, (first_column, column_weights)) in columns.iter().enumerate() {
                let sum = &mut sums[x * channels..][..channels];
                for (dx, &wx) in column_weights.iter().enumerate() {
                    let pixel = &row[(first_column + dx) * channels..][..channels];
                    let weight = wx * wy;
                    let a = if alpha {
                        f32::from(pixel[3]) / 255.0
                    } else {
                        1.0
                    };
                    for c in 0..channels {
                        let value = f32::from(pixel[c]);
                        sum[c] += if alpha && c < 3 { value * a } else { value } * weight;
                    }
                }
            }
        }
        for sum in sums.chunks_exact(channels) {
            let a = if alpha { sum[3] / 255.0 } else { 1.0 };
            for (c, &value) in sum.iter().enumerate() {
                let value = match () {
                    _ if alpha && c < 3 && a > 0.0 => value / a,
                    _ if alpha && c < 3 => 0.0,
                    _ => value,
                };
                out.push(value.round().clamp(0.0, 255.0) as u8);
            }
        }
    }
    out
}

/// For each of `to` output pixels along one side, the first input pixel it covers and the
/// weight of each input pixel from there, adding up to 1.
fn spans(from: usize, to: usize) -> Vec<(usize, Vec<f32>)> {
    let scale = from as f64 / to as f64;
    (0..to)
        .map(|i| {
            let (start, end) = (i as f64 * scale, ((i + 1) as f64 * scale).min(from as f64));
            let first = start.floor() as usize;
            let last = (end.ceil() as usize).min(from);
            let weights = (first..last)
                .map(|j| {
                    let covered = end.min(j as f64 + 1.0) - start.max(j as f64);
                    (covered / (end - start)) as f32
                })
                .collect();
            (first, weights)
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::downscale;

    /// Halving averages each 2 × 2 block; a fully transparent pixel lends no color.
    #[test]
    fn halving_averages_each_block_and_transparent_pixels_lend_no_color() {
        #[rustfmt::skip]
        let rgba = [
            200, 0, 0, 255,   100, 0, 0, 255,
            0, 0, 0, 0,       0, 0, 0, 0,
        ];

        let out = downscale(&rgba, 2, 2, 4, 1, 1);

        assert_eq!(out, [150, 0, 0, 128]);
    }

    /// A third of the way: each output pixel covers one and a half input pixels.
    #[test]
    fn a_fractional_scale_weights_each_input_pixel_by_how_much_it_covers() {
        let gray = [0, 90, 180];

        let out = downscale(&gray, 3, 1, 1, 2, 1);

        // (0 × 1 + 90 × 0.5) / 1.5 and (90 × 0.5 + 180 × 1) / 1.5.
        assert_eq!(out, [30, 150]);
    }
}
