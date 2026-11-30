//! JPEG: decoding with the pure-Rust zune-jpeg, and re-encoding (jpegli, mozjpeg as fallback)
//! at the lowest quality setting whose output meets the SSIMULACRA2 target.

use zune_jpeg::JpegDecoder;
use zune_jpeg::zune_core::bytestream::ZCursor;
use zune_jpeg::zune_core::colorspace::ColorSpace;
use zune_jpeg::zune_core::options::DecoderOptions;

use crate::budget::Deadline;
use crate::jpeg_encode::{Image, encode};
use crate::quality_search;
use crate::score::{Layout, Scorer};
use crate::{EngineError, MAX_DIMENSION, Search, check_size, content};

/// The quality settings the search covers (libjpeg scale). Above 95 the files grow fast for
/// little gain.
const QUALITY_MIN: u8 = 30;
pub(crate) const QUALITY_MAX: u8 = 95;

pub(crate) const JPEG_SIGNATURE: &[u8] = &[0xFF, 0xD8, 0xFF];
/// APP2 segments start with this, then a sequence number and a count (ICC.1, annex B.4).
pub(crate) const ICC_TAG: &[u8] = b"ICC_PROFILE\0";

/// Decoded JPEG pixels: RGB8, rows top to bottom with no padding.
pub(crate) struct Jpeg {
    pub width: u32,
    pub height: u32,
    pub rgb: Vec<u8>,
    /// The color model of the input. Gray, YCbCr and RGB re-encode; CMYK and YCCK do not.
    pub input_colorspace: ColorSpace,
}

fn invalid(error: impl std::fmt::Display) -> EngineError {
    EngineError::InvalidJpeg {
        reason: error.to_string(),
    }
}

/// Decodes the whole JPEG. Checks the size against the limits before anything is allocated
/// for pixels. Strict mode: a truncated or corrupt file is an error, not a gray-filled image.
pub(crate) fn decode_jpeg(input: &[u8]) -> Result<Jpeg, EngineError> {
    let options = DecoderOptions::default()
        .set_strict_mode(true)
        .set_max_width(MAX_DIMENSION as usize)
        .set_max_height(MAX_DIMENSION as usize)
        .jpeg_set_out_colorspace(ColorSpace::RGB);
    let mut decoder = JpegDecoder::new_with_options(ZCursor::new(input), options);
    decoder.decode_headers().map_err(invalid)?;
    let (width, height) = decoder
        .dimensions()
        .ok_or_else(|| invalid("no frame header"))?;
    let (width, height) = (width as u32, height as u32);
    check_size(width, height)?;
    let input_colorspace = decoder
        .input_colorspace()
        .ok_or_else(|| invalid("no color space"))?;
    let rgb = decoder.decode().map_err(invalid)?;
    if rgb.len() != width as usize * height as usize * 3 {
        return Err(invalid("decoder returned the wrong number of pixels"));
    }
    Ok(Jpeg {
        width,
        height,
        rgb,
        input_colorspace,
    })
}

/// Searches jpegli quality settings for the smallest output that meets `target`.
///
/// The search bisects for the lowest quality that passes; lower quality means a smaller file.
/// When the top of the range fails, nothing passes and the JPEG is already optimal. An encode
/// that fails in both jpegli and mozjpeg stops the search and is reported.
///
/// Lossless returns nothing: rewriting a JPEG without decoding it (jpegtran-style) is #30.
/// CMYK and YCCK input returns nothing too: re-encoding them as RGB would change their colors.
pub(crate) fn optimize(
    input: &[u8],
    target: Option<f64>,
    deadline: &Deadline,
) -> Result<Search, EngineError> {
    let jpeg = decode_jpeg(input)?;
    let content = Some(content::classify(&jpeg.rgb, 3, jpeg.width, jpeg.height));
    let gray = match jpeg.input_colorspace {
        ColorSpace::Luma => true,
        ColorSpace::YCbCr | ColorSpace::RGB => false,
        _ => {
            return Ok(Search {
                content,
                ..Search::default()
            });
        }
    };
    let segments = crate::metadata::jpeg_metadata_segments(input);
    let profile = icc_profile(&segments);
    let found = match target {
        Some(target) => search(
            &jpeg.rgb,
            jpeg.width,
            jpeg.height,
            gray,
            &segments,
            profile.as_deref(),
            target,
            input.len(),
            deadline,
        ),
        None => Search::default(),
    };
    Ok(Search { content, ..found })
}

/// Searches jpegli quality settings for the smallest encoding of these RGB8 pixels that meets
/// `target`. `gray` encodes one channel only. `profile` is the image's ICC profile, which the
/// scores take into account. A failing output of `size_limit` bytes or more ends the search:
/// lower quality fails the target, and higher quality is no smaller.
#[allow(clippy::too_many_arguments)]
pub(crate) fn search(
    rgb: &[u8],
    width: u32,
    height: u32,
    gray: bool,
    markers: &[(u8, Vec<u8>)],
    profile: Option<&[u8]>,
    target: f64,
    size_limit: usize,
    deadline: &Deadline,
) -> Search {
    let luma: Vec<u8>;
    let image = Image {
        pixels: if gray {
            luma = rgb.iter().step_by(3).copied().collect();
            &luma
        } else {
            rgb
        },
        width,
        height,
        gray,
    };
    let qualities = quality_search::Qualities {
        range: QUALITY_MIN..=QUALITY_MAX,
        last_resort: None,
        pixels: u64::from(width) * u64::from(height),
    };
    quality_search::search(
        qualities,
        target,
        size_limit,
        deadline,
        |quality| encode(&image, quality, markers).ok(),
        || Scorer::new(rgb, Layout::Rgb, width, height, profile, deadline),
        |scorer, bytes| {
            let decoded = decode_jpeg(bytes).ok()?;
            scorer.score(&decoded.rgb, deadline)
        },
    )
    .0
}

/// The ICC profile from APP2 segments, in sequence order; None when it is missing or incomplete.
pub(crate) fn icc_profile(segments: &[(u8, Vec<u8>)]) -> Option<Vec<u8>> {
    let mut parts: Vec<(u8, u8, &[u8])> = segments
        .iter()
        .filter(|(marker, _)| *marker == 0xE2)
        .filter_map(|(_, data)| {
            let rest = data.strip_prefix(ICC_TAG)?;
            let (&[seq, count], chunk) = rest.split_first_chunk::<2>()?;
            Some((seq, count, chunk))
        })
        .collect();
    parts.sort_by_key(|(seq, _, _)| *seq);
    let count = parts.first()?.1;
    let complete = usize::from(count) == parts.len()
        && parts
            .iter()
            .zip(1..)
            .all(|((seq, c, _), n)| *seq == n && *c == count);
    complete.then(|| {
        parts
            .into_iter()
            .flat_map(|(_, _, chunk)| chunk.to_vec())
            .collect()
    })
}

#[cfg(test)]
mod tests {
    use crate::jpeg_encode::{Encoder, hooks};
    use crate::{MetadataPolicy, OptimizeOptions, Quality, UnchangedReason, optimize};

    /// The photo keeps all its metadata, so only the encoders decide whether it changes.
    const KEEP_ALL: MetadataPolicy = MetadataPolicy {
        remove_location: false,
        keep_other: true,
    };

    fn photo() -> Vec<u8> {
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/photo-12mp.jpg");
        std::fs::read(path).unwrap()
    }

    /// Runs `optimize` on the photo at Smallest with the given encoders failing.
    fn optimize_with_failing(jpegli: bool, mozjpeg: bool) -> (crate::OptimizeResult, usize, usize) {
        let _lock = hooks::LOCK.lock().unwrap_or_else(|e| e.into_inner());
        hooks::set_failing(jpegli, mozjpeg);
        let options = OptimizeOptions {
            quality: Quality::Smallest,
            time_budget_ms: None,
            metadata: KEEP_ALL,
        };
        let result = optimize(photo(), options);
        let counts = (
            hooks::encodes(Encoder::Jpegli),
            hooks::encodes(Encoder::Mozjpeg),
        );
        hooks::set_failing(false, false);
        (result.unwrap(), counts.0, counts.1)
    }

    #[test]
    fn when_jpegli_fails_mozjpeg_encodes_an_output_that_meets_the_target() {
        let (result, jpegli, mozjpeg) = optimize_with_failing(true, false);

        assert!(result.report.changed);
        assert!(result.report.score >= crate::SMALLEST_SCORE);
        assert!(result.bytes.len() < photo().len());
        assert!(super::decode_jpeg(&result.bytes).is_ok());
        assert_eq!(jpegli, 0);
        assert!(mozjpeg > 0);
    }

    #[test]
    fn jpegli_is_used_while_it_works() {
        let (result, jpegli, mozjpeg) = optimize_with_failing(false, false);

        assert!(result.report.changed);
        assert!(jpegli > 0);
        assert_eq!(mozjpeg, 0);
    }

    /// At a target of 90 the photo only passes at qualities whose output is larger than the input.
    /// The search stops at the first failing quality that is no smaller than the input (91,
    /// after 95, 63, 79 and 87) instead of bisecting on to 93.
    #[test]
    fn the_search_stops_once_a_failing_output_is_no_smaller_than_the_input() {
        let _lock = hooks::LOCK.lock().unwrap_or_else(|e| e.into_inner());
        hooks::set_failing(false, false);
        let options = OptimizeOptions {
            quality: Quality::Target { score: 90.0 },
            time_budget_ms: None,
            metadata: KEEP_ALL,
        };

        let result = optimize(photo(), options).unwrap();

        assert_eq!(
            result.report.unchanged_reason,
            Some(UnchangedReason::AlreadyOptimal)
        );
        assert_eq!(hooks::encodes(Encoder::Jpegli), 5);
    }

    #[test]
    fn when_both_encoders_fail_the_input_comes_back_and_says_so() {
        let (result, _, _) = optimize_with_failing(true, true);

        assert_eq!(result.bytes, photo());
        assert_eq!(
            result.report.unchanged_reason,
            Some(UnchangedReason::EncodeFailed)
        );
    }
}
