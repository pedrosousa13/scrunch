//! JPEG: decoding with the pure-Rust zune-jpeg, a lossless rewrite of the coefficients (mozjpeg;
//! or zenjpeg, #200), and re-encoding (jpegli, mozjpeg as fallback; or zenjpeg, #186) at the
//! lowest quality setting whose output meets the SSIMULACRA2 target.

use zune_jpeg::JpegDecoder;
use zune_jpeg::zune_core::bytestream::ZCursor;
use zune_jpeg::zune_core::colorspace::ColorSpace;
use zune_jpeg::zune_core::options::DecoderOptions;

use crate::budget::{Deadline, Step, estimate};
use crate::jpeg_encode::{Image, JpegEncoder, encode, transcode};
use crate::quality_search;
use crate::score::{Layout, Scorer};
use crate::{Candidate, EngineError, MAX_DIMENSION, Search, check_size, content};

/// The quality settings the search covers (libjpeg scale), for every encoder. Above 95 the files
/// grow fast for little gain. On the screenshots at Smallest, zenjpeg's output scores about 2
/// above the target, a sign that the search stops at 30; but a floor of 20 or 10 made its totals
/// larger on the parity fixtures (+1.4% and +0.4% against jpegli at Balanced, -1.1% at 30): the
/// screenshots get smaller, the photos larger (#186, docs/benchmarks/2026-12-05-pure-rust-jpeg.md).
pub(crate) const QUALITY_MIN: u8 = 30;
pub(crate) const QUALITY_MAX: u8 = 95;

pub(crate) const JPEG_SIGNATURE: &[u8] = &[0xFF, 0xD8, 0xFF];
/// APP2 segments start with this, then a sequence number and a count (ICC.1, annex B.4).
pub(crate) const ICC_TAG: &[u8] = b"ICC_PROFILE\0";

/// Decoded JPEG pixels: RGB8, rows top to bottom with no padding.
pub(crate) struct Jpeg {
    pub width: u32,
    pub height: u32,
    pub rgb: Vec<u8>,
    /// The color model of the input. Gray, YCbCr and RGB re-encode; CMYK and YCCK are only
    /// rewritten losslessly.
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

/// The stored width and height, from the headers only.
pub(crate) fn dimensions(input: &[u8]) -> Result<(u32, u32), EngineError> {
    let options = DecoderOptions::default()
        .set_strict_mode(true)
        .set_max_width(MAX_DIMENSION as usize)
        .set_max_height(MAX_DIMENSION as usize);
    let mut decoder = JpegDecoder::new_with_options(ZCursor::new(input), options);
    decoder.decode_headers().map_err(invalid)?;
    let (width, height) = decoder
        .dimensions()
        .ok_or_else(|| invalid("no frame header"))?;
    Ok((width as u32, height as u32))
}

/// The smallest JPEG this input can become: the lossless rewrite, and the smallest output of
/// the quality search that meets `target`.
///
/// The rewrite ([`transcode`]) keeps the DCT coefficients, so its pixels are identical and it
/// is a candidate at every preset, Lossless included. A rewrite that fails is left out; the
/// input then stays as it is unless the search finds something.
///
/// The search bisects for the lowest quality that passes; lower quality means a smaller file.
/// When the top of the range fails, nothing passes. An encode that fails (in both jpegli and
/// mozjpeg, or in zenjpeg, as `encoder` picks) stops the search and is reported.
///
/// CMYK and YCCK input gets the rewrite only: re-encoding them as RGB would change their colors.
pub(crate) fn optimize(
    input: &[u8],
    target: Option<f64>,
    encoder: JpegEncoder,
    deadline: &Deadline,
) -> Result<Search, EngineError> {
    let segments = crate::metadata::jpeg_metadata_segments(input);
    optimize_with(input, &segments, target, encoder, deadline)
}

/// Like [`optimize`], with `segments` (APPn or COM) copied into every candidate instead of the
/// input's metadata: the primary image of an HDR JPEG keeps its own, its index among them (#171).
pub(crate) fn optimize_with(
    input: &[u8],
    segments: &[(u8, Vec<u8>)],
    target: Option<f64>,
    encoder: JpegEncoder,
    deadline: &Deadline,
) -> Result<Search, EngineError> {
    let jpeg = decode_jpeg(input)?;
    let content = Some(content::classify(&jpeg.rgb, 3, jpeg.width, jpeg.height));
    let pixels = u64::from(jpeg.width) * u64::from(jpeg.height);
    let rewrite = deadline
        .allows_first(estimate(Step::JpegRewrite, pixels))
        .then(|| transcode(input, segments, encoder, deadline))
        .and_then(Result::ok)
        .map(|bytes| Candidate {
            bytes,
            score: 100.0,
        });
    let gray = match jpeg.input_colorspace {
        ColorSpace::Luma => Some(true),
        ColorSpace::YCbCr | ColorSpace::RGB => Some(false),
        _ => None,
    };
    let mut found = match (gray, target) {
        (Some(gray), Some(target)) => {
            let profile = icc_profile(segments);
            // A lossy output no smaller than the rewrite is of no use.
            let size_limit = rewrite.as_ref().map_or(input.len(), |c| c.bytes.len());
            search(
                &jpeg.rgb,
                jpeg.width,
                jpeg.height,
                gray,
                segments,
                profile.as_deref(),
                target,
                size_limit,
                encoder,
                deadline,
            )
        }
        _ => Search::default(),
    };
    found.candidates.extend(rewrite);
    Ok(Search { content, ..found })
}

/// Searches `encoder`'s quality settings for the smallest encoding of these RGB8 pixels that meets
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
    encoder: JpegEncoder,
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
    let pixels = u64::from(width) * u64::from(height);
    let qualities = quality_search::Qualities {
        range: QUALITY_MIN..=QUALITY_MAX,
        last_resort: None,
        pixels,
        encode: estimate(Step::JpegEncode, pixels),
    };
    quality_search::search(
        qualities,
        target,
        size_limit,
        deadline,
        |quality| encode(&image, quality, markers, encoder, deadline).ok(),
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
    use crate::jpeg_encode::{EncoderLibrary, hooks};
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

    /// Runs `optimize` on the photo at Smallest with the given encoders failing, and the
    /// lossless rewrite when `rewrite` fails.
    fn optimize_with_failing(
        jpegli: bool,
        mozjpeg: bool,
        rewrite: bool,
    ) -> (crate::OptimizeResult, usize, usize) {
        let _lock = hooks::LOCK.lock().unwrap_or_else(|e| e.into_inner());
        hooks::set_failing(jpegli, mozjpeg);
        hooks::set_transcode_failing(rewrite);
        let options = OptimizeOptions {
            quality: Quality::Smallest,
            time_budget_ms: None,
            metadata: KEEP_ALL,
            shrink_hdr: true,
            pure_rust_png: false,
            own_png_quantizer: false,
            pure_rust_webp: false,
            pure_rust_jpeg: false,
        };
        let result = optimize(photo(), options);
        let counts = (
            hooks::encodes(EncoderLibrary::Jpegli),
            hooks::encodes(EncoderLibrary::Mozjpeg),
        );
        hooks::set_failing(false, false);
        (result.unwrap(), counts.0, counts.1)
    }

    #[test]
    fn when_jpegli_fails_mozjpeg_encodes_an_output_that_meets_the_target() {
        let (result, jpegli, mozjpeg) = optimize_with_failing(true, false, false);

        assert!(result.report.changed);
        assert!(result.report.score >= crate::SMALLEST_SCORE);
        assert!(result.bytes.len() < photo().len());
        assert!(super::decode_jpeg(&result.bytes).is_ok());
        assert_eq!(jpegli, 0);
        assert!(mozjpeg > 0);
    }

    #[test]
    fn jpegli_is_used_while_it_works() {
        let (result, jpegli, mozjpeg) = optimize_with_failing(false, false, false);

        assert!(result.report.changed);
        assert!(jpegli > 0);
        assert_eq!(mozjpeg, 0);
    }

    /// At a target of 90 the photo only passes at qualities whose output is larger than the
    /// lossless rewrite. The search stops at the first failing quality that is no smaller than
    /// the rewrite (87, after 95, 63 and 79) instead of bisecting on, and the rewrite wins.
    #[test]
    fn the_search_stops_once_a_failing_output_is_no_smaller_than_the_rewrite() {
        let _lock = hooks::LOCK.lock().unwrap_or_else(|e| e.into_inner());
        hooks::set_failing(false, false);
        let options = OptimizeOptions {
            quality: Quality::Target { score: 90.0 },
            time_budget_ms: None,
            metadata: KEEP_ALL,
            shrink_hdr: true,
            pure_rust_png: false,
            own_png_quantizer: false,
            pure_rust_webp: false,
            pure_rust_jpeg: false,
        };

        let result = optimize(photo(), options).unwrap();

        assert!(result.report.changed);
        assert_eq!(result.report.score, 100.0);
        assert!(pixels(&result.bytes) == pixels(&photo()));
        assert_eq!(hooks::encodes(EncoderLibrary::Jpegli), 4);
    }

    #[test]
    fn when_both_encoders_and_the_rewrite_fail_the_input_comes_back_and_says_so() {
        let (result, _, _) = optimize_with_failing(true, true, true);

        assert_eq!(result.bytes, photo());
        assert_eq!(
            result.report.unchanged_reason,
            Some(UnchangedReason::EncodeFailed)
        );
    }

    fn at(quality: Quality) -> crate::OptimizeResult {
        let options = OptimizeOptions {
            quality,
            time_budget_ms: None,
            metadata: KEEP_ALL,
            shrink_hdr: true,
            pure_rust_png: false,
            own_png_quantizer: false,
            pure_rust_webp: false,
            pure_rust_jpeg: false,
        };
        optimize(photo(), options).unwrap()
    }

    fn pixels(jpeg: &[u8]) -> Vec<u8> {
        super::decode_jpeg(jpeg).unwrap().rgb
    }

    #[test]
    fn lossless_rewrites_the_photo_smaller_with_the_same_pixels() {
        let _lock = hooks::LOCK.lock().unwrap_or_else(|e| e.into_inner());
        hooks::set_failing(false, false);

        let result = at(Quality::Lossless);

        assert!(result.report.changed);
        assert!(result.bytes.len() < photo().len());
        assert_eq!(result.report.score, 100.0);
        assert!(pixels(&result.bytes) == pixels(&photo()));
        assert_eq!(hooks::encodes(EncoderLibrary::Jpegli), 0);
    }

    /// The rewrite keeps the metadata segments the lossy encoders copy.
    #[test]
    fn the_rewrite_keeps_the_metadata_the_lossy_output_keeps() {
        let _lock = hooks::LOCK.lock().unwrap_or_else(|e| e.into_inner());
        hooks::set_failing(false, false);
        let segments = crate::metadata::jpeg_metadata_segments;

        let lossless = at(Quality::Lossless);
        let lossy = at(Quality::Smallest);

        assert!(!segments(&lossless.bytes).is_empty());
        assert_eq!(segments(&lossless.bytes), segments(&lossy.bytes));
    }

    #[test]
    fn when_the_rewrite_fails_lossless_returns_the_input_as_before() {
        let _lock = hooks::LOCK.lock().unwrap_or_else(|e| e.into_inner());
        hooks::set_failing(false, false);
        hooks::set_transcode_failing(true);

        let result = at(Quality::Lossless);
        hooks::set_failing(false, false);

        assert_eq!(result.bytes, photo());
        assert_eq!(
            result.report.unchanged_reason,
            Some(UnchangedReason::AlreadyOptimal)
        );
    }

    /// Lossy output keeps the smaller of the rewrite and the search's output. On the photo, 85
    /// is a target where the search only passes at outputs larger than the rewrite, so the
    /// rewrite wins; at Smallest the search finds a smaller one.
    #[test]
    fn a_target_of_85_keeps_the_rewrite_and_smallest_beats_it() {
        let _lock = hooks::LOCK.lock().unwrap_or_else(|e| e.into_inner());
        hooks::set_failing(false, false);
        let rewrite = at(Quality::Lossless).bytes;

        let at_85 = at(Quality::Target { score: 85.0 });
        let smallest = at(Quality::Smallest);

        assert_eq!(at_85.bytes, rewrite);
        assert_eq!(at_85.report.score, 100.0);
        assert!(smallest.bytes.len() < rewrite.len());
        assert!(smallest.report.score < 100.0);
    }

    /// A CMYK JPEG is not re-encoded (its colors would change) but is rewritten: the same
    /// coefficients decode to the same colors, at every preset.
    #[test]
    fn a_cmyk_jpeg_gets_only_the_rewrite() {
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/cmyk.jpg");
        let input = std::fs::read(path).unwrap();
        let _lock = hooks::LOCK.lock().unwrap_or_else(|e| e.into_inner());
        hooks::set_failing(false, false);

        for quality in [Quality::Lossless, Quality::Smallest] {
            let options = OptimizeOptions {
                quality,
                time_budget_ms: None,
                metadata: KEEP_ALL,
                shrink_hdr: true,
                pure_rust_png: false,
                own_png_quantizer: false,
                pure_rust_webp: false,
                pure_rust_jpeg: false,
            };
            let result = optimize(input.clone(), options).unwrap();

            assert!(result.report.changed, "{quality:?}");
            assert!(result.bytes.len() < input.len(), "{quality:?}");
            assert_eq!(result.report.score, 100.0, "{quality:?}");
            assert!(pixels(&result.bytes) == pixels(&input), "{quality:?}");
        }
        assert_eq!(hooks::encodes(EncoderLibrary::Jpegli), 0);
    }
}
