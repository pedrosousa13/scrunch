//! JPEG: decoding with the pure-Rust zune-jpeg, and re-encoding (jpegli, mozjpeg as fallback)
//! at the lowest quality setting whose output meets the SSIMULACRA2 target.

use std::time::Duration;

use quantette::deps::palette::Srgb;
use quantette::deps::palette::cast::from_component_slice;
use zune_jpeg::JpegDecoder;
use zune_jpeg::zune_core::bytestream::ZCursor;
use zune_jpeg::zune_core::colorspace::ColorSpace;
use zune_jpeg::zune_core::options::DecoderOptions;

use crate::budget::{Deadline, timed};
use crate::jpeg_encode::{Image, encode};
use crate::score::Scorer;
use crate::{Candidate, EngineError, MAX_DIMENSION, Search, check_size};

/// The quality settings the search covers (libjpeg scale). Above 95 the files grow fast for
/// little gain.
const QUALITY_MIN: u8 = 30;
pub(crate) const QUALITY_MAX: u8 = 95;
/// Targets from this score up are tried at the top of the range first, since on photos jpegli
/// needs a quality near 95 to reach a SSIMULACRA2 of 90. Lower targets start mid-range, which
/// usually passes and saves a trial.
const TOP_FIRST_FROM: f64 = 80.0;
/// The search stops when the bracket around the lowest passing quality is this narrow.
const QUALITY_PRECISION: u8 = 3;

pub(crate) const JPEG_SIGNATURE: &[u8] = &[0xFF, 0xD8, 0xFF];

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
    let Some(target) = target else {
        return Ok(Search::default());
    };
    let gray = match jpeg.input_colorspace {
        ColorSpace::Luma => true,
        ColorSpace::YCbCr | ColorSpace::RGB => false,
        _ => return Ok(Search::default()),
    };
    let markers = metadata_segments(input);
    Ok(search(
        &jpeg.rgb,
        jpeg.width,
        jpeg.height,
        gray,
        &markers,
        target,
        input.len(),
        deadline,
    ))
}

/// Searches jpegli quality settings for the smallest encoding of these RGB8 pixels that meets
/// `target`. `gray` encodes one channel only. A failing output of `size_limit` bytes or more ends
/// the search: lower quality fails the target, and higher quality is no smaller.
#[allow(clippy::too_many_arguments)]
pub(crate) fn search(
    rgb: &[u8],
    width: u32,
    height: u32,
    gray: bool,
    markers: &[(u8, Vec<u8>)],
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
    let pixels: &[Srgb<u8>] = from_component_slice(rgb);
    if !deadline.allows(Duration::ZERO) {
        return Search::default();
    }
    // The first two trials' encodes run alongside the metric's reference side, which takes
    // about as long: three single-threaded jobs at once.
    let first_mid = (QUALITY_MIN + QUALITY_MAX).div_ceil(2);
    let (scorer, encode_time, mut prepared) = std::thread::scope(|scope| {
        let mid = scope.spawn(|| encode(&image, first_mid, markers));
        let top = scope.spawn(|| timed(|| encode(&image, QUALITY_MAX, markers)));
        let scorer = Scorer::new(pixels, width, height, deadline);
        let (top, encode_time) = top.join().unwrap_or_else(|p| std::panic::resume_unwind(p));
        let mid = mid.join().unwrap_or_else(|p| std::panic::resume_unwind(p));
        (
            scorer,
            encode_time,
            vec![(QUALITY_MAX, top), (first_mid, mid)],
        )
    });
    let Some(scorer) = scorer else {
        return Search::default();
    };

    // A trial is an encode, unless it was prepared above, then a decode and a score.
    let mut score_time = Duration::ZERO;
    let mut trial = |quality: u8| -> Trial {
        let ready = prepared.iter().position(|(q, _)| *q == quality);
        let estimate = score_time
            + if ready.is_some() {
                Duration::ZERO
            } else {
                encode_time
            };
        if !deadline.allows(estimate) {
            return Trial::OutOfTime;
        }
        let encoded = match ready {
            Some(i) => prepared.swap_remove(i).1,
            None => encode(&image, quality, markers),
        };
        let Ok(bytes) = encoded else {
            return Trial::EncodeFailed;
        };
        let (score, elapsed) = timed(|| {
            let decoded = decode_jpeg(&bytes).ok()?;
            scorer.score(from_component_slice(&decoded.rgb), deadline)
        });
        score_time = elapsed;
        match score {
            Some(score) => Trial::Scored(Candidate { bytes, score }),
            // The output does not decode, or the budget stopped the metric.
            None if deadline.cut_short() => Trial::OutOfTime,
            None => Trial::EncodeFailed,
        }
    };

    // Invariant: once something passed, hi is the lowest quality known to pass; lo is the
    // highest known to fail, or QUALITY_MIN.
    let (mut lo, mut hi) = (QUALITY_MIN, QUALITY_MAX);
    let mut search = Search::default();
    let mut best: Option<Candidate> = None;
    let mut quality = if target < TOP_FIRST_FROM {
        first_mid
    } else {
        QUALITY_MAX
    };
    loop {
        let candidate = match trial(quality) {
            Trial::Scored(candidate) => candidate,
            Trial::OutOfTime => break,
            Trial::EncodeFailed => {
                search.encode_failed = true;
                break;
            }
        };
        if candidate.score >= target {
            hi = quality;
            if best
                .as_ref()
                .is_none_or(|b| candidate.bytes.len() < b.bytes.len())
            {
                best = Some(candidate);
            }
        } else {
            lo = quality;
            // Higher quality only makes the file bigger, and lower quality fails the target:
            // when this failing output is already no smaller than the input, nothing can be.
            if candidate.bytes.len() >= size_limit {
                break;
            }
        }
        quality = match best {
            // Nothing passed yet: the top of the range is the last hope.
            None if quality < QUALITY_MAX => QUALITY_MAX,
            None => break,
            Some(_) if hi - lo <= QUALITY_PRECISION => break,
            Some(_) => lo + (hi - lo).div_ceil(2),
        };
    }
    search.candidates.extend(best);
    search
}

/// How one trial ended.
enum Trial {
    Scored(Candidate),
    OutOfTime,
    EncodeFailed,
}

/// The input's metadata segments, to copy into the output: APP1 to APP13 and APP15 (EXIF with
/// the orientation, ICC profile, XMP, IPTC) and comments. Leaves out APP0 (JFIF), which jpegli
/// writes itself, and APP14 (Adobe), whose color transform flag would not match the new data.
/// Only called on input zune-jpeg decoded; every length is still checked.
pub(crate) fn metadata_segments(input: &[u8]) -> Vec<(u8, Vec<u8>)> {
    let mut segments = Vec::new();
    let mut rest = input.get(2..).unwrap_or_default();
    // Each marker is one or more 0xFF fill bytes, then the marker code.
    while let Some(start) = rest.iter().position(|&b| b != 0xFF) {
        if start == 0 {
            break;
        }
        let marker = rest[start];
        rest = &rest[start + 1..];
        // Start of scan or end of image: no more metadata.
        if marker == 0xDA || marker == 0xD9 {
            break;
        }
        // Markers with no length.
        if marker == 0x01 || (0xD0..=0xD7).contains(&marker) {
            continue;
        }
        let Some(&[hi, lo]) = rest.first_chunk::<2>() else {
            break;
        };
        let len = usize::from(u16::from_be_bytes([hi, lo]));
        let Some(data) = rest.get(2..len.max(2)) else {
            break;
        };
        let keep = matches!(marker, 0xE1..=0xED | 0xEF | 0xFE);
        if keep {
            segments.push((marker, data.to_vec()));
        }
        rest = &rest[len.max(2)..];
    }
    segments
}

#[cfg(test)]
mod tests {
    use crate::jpeg_encode::{Encoder, hooks};
    use crate::{OptimizeOptions, Quality, UnchangedReason, optimize};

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
