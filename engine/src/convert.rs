//! Converting between PNG and JPEG, for apps that ask the clipboard for a format other than the
//! one copied (#7). The color profile and EXIF (orientation) go with the pixels.

use std::borrow::Cow;

use zune_jpeg::zune_core::colorspace::ColorSpace;

use crate::budget::Deadline;
use crate::jpeg::{self, JPEG_SIGNATURE, QUALITY_MAX};
use crate::jpeg_encode::{Image, encode};
use crate::{
    EngineError, ImageFormat, OptimizeOptions, PNG_SIGNATURE, PngFacts, decode_png, optimize,
    png_search,
};

/// APP2 segments start with this, then a sequence number and a count (ICC.1, annex B.4).
const ICC_TAG: &[u8] = b"ICC_PROFILE\0";
/// APP1 segments with EXIF start with this.
const EXIF_TAG: &[u8] = b"Exif\0\0";
/// The most data one JPEG segment holds: its 16-bit length counts itself.
const SEGMENT_MAX: usize = 65_533;

/// Makes the smallest image in `format` that meets `options.quality`, from a PNG or JPEG.
///
/// To the input's own format this is [`optimize`], so the output may be the input. Across
/// formats the output may be larger than the input: the caller asked for that format. JPEG has
/// no transparency, so a PNG with any transparent pixel is refused rather than flattened.
/// When the budget runs out, or at Lossless (JPEG cannot be lossless), a JPEG is encoded at the
/// highest quality the search uses.
#[uniffi::export]
pub fn convert(
    input: Vec<u8>,
    format: ImageFormat,
    options: OptimizeOptions,
) -> Result<Vec<u8>, EngineError> {
    let source = if input.starts_with(PNG_SIGNATURE) {
        ImageFormat::Png
    } else if input.starts_with(JPEG_SIGNATURE) {
        ImageFormat::Jpeg
    } else {
        return Err(EngineError::UnsupportedFormat);
    };
    if source == format {
        return optimize(input, options).map(|result| result.bytes);
    }
    let deadline = Deadline::new(options.time_budget_ms.map(std::time::Duration::from_millis));
    let target = options.quality.min_score();
    match format {
        ImageFormat::Jpeg => png_to_jpeg(&input, target, &deadline),
        ImageFormat::Png => jpeg_to_png(&input, target, &deadline),
    }
}

/// False when the image has a pixel that is not fully opaque, so it cannot become a JPEG.
/// JPEGs are always opaque.
#[uniffi::export]
pub fn is_opaque(input: Vec<u8>) -> Result<bool, EngineError> {
    if input.starts_with(PNG_SIGNATURE) {
        let (decoded, _) = decode_png(&input)?;
        Ok(decoded.rgba.as_chunks::<4>().0.iter().all(|p| p[3] == 255))
    } else if input.starts_with(JPEG_SIGNATURE) {
        Ok(true)
    } else {
        Err(EngineError::UnsupportedFormat)
    }
}

/// An ICC profile's colour space (header bytes 16 to 19) must match the pixels: a GRAY profile
/// goes only with grayscale pixels, and any other only with colour ones.
fn profile_fits(profile: &[u8], gray: bool) -> bool {
    (profile.get(16..20) == Some(b"GRAY".as_slice())) == gray
}

fn cannot(reason: &str) -> EngineError {
    EngineError::CannotConvert {
        reason: reason.into(),
    }
}

fn png_to_jpeg(
    input: &[u8],
    target: Option<f64>,
    deadline: &Deadline,
) -> Result<Vec<u8>, EngineError> {
    let (decoded, facts) = decode_png(input)?;
    let mut rgb = Vec::with_capacity(decoded.rgba.len() / 4 * 3);
    for pixel in decoded.rgba.as_chunks::<4>().0 {
        if pixel[3] != 255 {
            return Err(cannot("the image has transparency, which JPEG cannot keep"));
        }
        rgb.extend_from_slice(&pixel[..3]);
    }
    drop(decoded.rgba);
    let (width, height) = (decoded.width, decoded.height);
    // PNG allows a GRAY profile only on grayscale pixels: keep both as a grayscale JPEG.
    let gray = facts
        .icc_profile
        .as_deref()
        .is_some_and(|p| profile_fits(p, true))
        && rgb
            .as_chunks::<3>()
            .0
            .iter()
            .all(|[r, g, b]| r == g && g == b);
    let markers = jpeg_markers(&facts, gray);
    let best = target.and_then(|target| {
        jpeg::search(
            &rgb,
            width,
            height,
            gray,
            &markers,
            target,
            usize::MAX,
            deadline,
        )
        .candidates
        .into_iter()
        .min_by_key(|c| c.bytes.len())
    });
    if let Some(best) = best {
        return Ok(best.bytes);
    }
    let luma: Vec<u8> = if gray {
        rgb.iter().step_by(3).copied().collect()
    } else {
        Vec::new()
    };
    let image = Image {
        pixels: if gray { &luma } else { &rgb },
        width,
        height,
        gray,
    };
    encode(&image, QUALITY_MAX, &markers).map_err(|_| cannot("the JPEG encoder failed"))
}

/// The PNG's ICC profile as APP2 segments, when it fits the JPEG's pixels, and its EXIF as an
/// APP1 segment.
fn jpeg_markers(facts: &PngFacts, gray: bool) -> Vec<(u8, Vec<u8>)> {
    let mut markers = Vec::new();
    if let Some(exif) = &facts.exif
        && EXIF_TAG.len() + exif.len() <= SEGMENT_MAX
    {
        markers.push((0xE1, [EXIF_TAG, exif].concat()));
    }
    if let Some(icc) = facts.icc_profile.as_ref().filter(|p| profile_fits(p, gray)) {
        let chunks: Vec<&[u8]> = icc.chunks(SEGMENT_MAX - ICC_TAG.len() - 2).collect();
        // The sequence number and count are one byte each.
        if let Ok(count) = u8::try_from(chunks.len()) {
            for (seq, chunk) in (1..=count).zip(chunks) {
                markers.push((0xE2, [ICC_TAG, &[seq, count], chunk].concat()));
            }
        }
    }
    markers
}

fn jpeg_to_png(
    input: &[u8],
    target: Option<f64>,
    deadline: &Deadline,
) -> Result<Vec<u8>, EngineError> {
    let decoded = jpeg::decode_jpeg(input)?;
    // The decoder's RGB for CMYK and YCCK is only approximate, as in `jpeg::optimize`.
    if !matches!(
        decoded.input_colorspace,
        ColorSpace::Luma | ColorSpace::YCbCr | ColorSpace::RGB
    ) {
        return Err(cannot("CMYK JPEGs are not converted"));
    }
    let gray = decoded.input_colorspace == ColorSpace::Luma;
    let segments = jpeg::metadata_segments(input);
    let mut info = png::Info::with_size(decoded.width, decoded.height);
    info.color_type = if gray {
        png::ColorType::Grayscale
    } else {
        png::ColorType::Rgb
    };
    info.bit_depth = png::BitDepth::Eight;
    info.icc_profile = icc_profile(&segments)
        .filter(|p| profile_fits(p, gray))
        .map(Cow::Owned);
    info.exif_metadata = segments
        .iter()
        .find_map(|(marker, data)| {
            (*marker == 0xE1)
                .then(|| data.strip_prefix(EXIF_TAG))
                .flatten()
        })
        .map(Cow::Borrowed);
    // A quick encoding; the PNG search below compresses it properly.
    let mut plain = Vec::new();
    {
        let mut encoder = png::Encoder::with_info(&mut plain, info)
            .map_err(|_| cannot("the PNG encoder failed"))?;
        encoder.set_compression(png::Compression::Fast);
        let mut writer = encoder
            .write_header()
            .map_err(|_| cannot("the PNG encoder failed"))?;
        let luma: Vec<u8>;
        let pixels = if gray {
            luma = decoded.rgb.iter().step_by(3).copied().collect();
            &luma
        } else {
            &decoded.rgb
        };
        writer
            .write_image_data(pixels)
            .map_err(|_| cannot("the PNG encoder failed"))?;
    }
    drop(decoded);
    let best = png_search::optimize(&plain, target, deadline)?
        .candidates
        .into_iter()
        .map(|c| c.bytes)
        .min_by_key(Vec::len);
    Ok(match best {
        Some(best) if best.len() < plain.len() => best,
        _ => plain,
    })
}

/// The ICC profile from APP2 segments, in sequence order; None when it is missing or incomplete.
fn icc_profile(segments: &[(u8, Vec<u8>)]) -> Option<Vec<u8>> {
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
