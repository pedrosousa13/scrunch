//! Converting between formats, for apps that ask the clipboard for a format other than the one
//! copied (#7): PNG and JPEG both ways, with the color profile and EXIF (orientation), and from
//! either to WebP and AVIF (#6), with the color profile and EXIF, the pixels turned upright.

use std::borrow::Cow;

use zune_jpeg::zune_core::colorspace::ColorSpace;

use crate::budget::{Deadline, SIX_K_PIXELS, Step, estimate};
use crate::jpeg::{self, ICC_TAG, QUALITY_MAX, icc_profile};
use crate::jpeg_encode::{EncodeSpeed, Image, JpegEncoder, encode_at};
use crate::metadata::EXIF_TAG;
use crate::score::Scorer;
use crate::{
    ContentKind, DecodedImage, EngineError, ImageFormat, OptimizeOptions, PngFacts, avif, content,
    decode_png, input_format, metadata, optimize, png_search, quality_search, rgb_to_rgba, webp,
};

/// The most data one JPEG segment holds: its 16-bit length counts itself.
const SEGMENT_MAX: usize = 65_533;

/// Makes the smallest image in `format` that meets `options.quality`, from a PNG or JPEG.
///
/// To the input's own format this is [`optimize`], so the output may be the input. Across
/// formats the output may be larger than the input: the caller asked for that format. JPEG has
/// no transparency, so a PNG with any transparent pixel is refused rather than flattened.
/// When the budget runs out, or at Lossless (JPEG cannot be lossless), a JPEG is encoded at the
/// highest quality the search uses. Above 6K, when that encode could end more than the slack
/// (3 s) past the budget, as near 100 MP, it uses the encoder's faster sequential settings
/// instead: the same quality, a larger file (#10).
///
/// WebP: a graphic ([`ContentKind`]) is lossless, and so is anything at Lossless. A photo gets
/// the lossy quality search, and is lossless when nothing lossy passes, or at the highest
/// quality the search uses when the budget runs out first. AVIF: always the lossy quality
/// search over ravif qualities 30 to 95; when nothing in that range meets the target, one more
/// trial at 100, the top of ravif's range, and when 100 passes the search narrows between 95
/// and 100 for the smallest that passes. When even 100 misses the target, the output is
/// the 100 encode, below the target: as JPEG returns its top quality when nothing passes. When
/// the budget runs out first, the output is the highest quality the search made. At Lossless,
/// AVIF has no practical lossless mode, so it is encoded at 95, as JPEG is at its top. WebP and
/// AVIF keep transparency. WebP is at most 16383 pixels wide and high; a larger image is
/// refused.
///
/// The output keeps the metadata `options.metadata` keeps: every format carries the EXIF that is
/// left, and WebP and AVIF the XMP packet too. WebP and AVIF viewers do not all apply the EXIF
/// orientation (AVIF's are meant to ignore it), so their pixels are turned upright and the EXIF
/// orientation (and the XMP's) set to 1. HDR images are refused across formats rather than
/// flattened: an HDR PNG has more range than an 8-bit JPEG, WebP or AVIF holds, and an HDR JPEG's
/// gain map would be lost.
#[uniffi::export]
pub fn convert(
    input: Vec<u8>,
    format: ImageFormat,
    options: OptimizeOptions,
) -> Result<Vec<u8>, EngineError> {
    let deadline = Deadline::new(options.time_budget_ms.map(std::time::Duration::from_millis));
    convert_with(input, format, options, &deadline)
}

/// [`convert`] under `deadline`, which a cancel ends too: Fit under's first step (#246).
pub(crate) fn convert_with(
    input: Vec<u8>,
    format: ImageFormat,
    options: OptimizeOptions,
    deadline: &Deadline,
) -> Result<Vec<u8>, EngineError> {
    let source = input_format(&input)?;
    if source == format {
        return optimize(input, options).map(|result| result.bytes);
    }
    if metadata::is_hdr(source, &input) {
        return Err(cannot(
            "it is an HDR image, which the asked format would flatten",
        ));
    }
    let input = metadata::strip(source, &input, options.metadata)?.unwrap_or(input);
    let target = options.quality.min_score();
    match format {
        ImageFormat::Jpeg => {
            let encoder = JpegEncoder::new(options.pure_rust_jpeg);
            png_to_jpeg(&input, target, encoder, deadline)
        }
        ImageFormat::Png => jpeg_to_png(
            &input,
            target,
            options.pure_rust_png,
            options.own_png_quantizer,
            deadline,
        ),
        ImageFormat::WebP => {
            let upright = Upright::of(&input, source)?;
            if upright.image.width.max(upright.image.height) > webp::MAX_DIMENSION {
                return Err(cannot(&format!(
                    "WebP images are at most {} pixels wide and high",
                    webp::MAX_DIMENSION
                )));
            }
            let encoder = webp::LossyEncoder::new(options.pure_rust_webp);
            let icc = upright.icc.as_deref();
            let output = to_webp(&upright.image, icc, target, encoder, deadline)?;
            upright.webp(&output, &upright.image)
        }
        ImageFormat::Avif => {
            let upright = Upright::of(&input, source)?;
            let (icc, exif) = (upright.icc.as_deref(), upright.exif.as_deref());
            let output = to_avif(&upright.image, icc, exif, target, deadline)?;
            upright.avif(output)
        }
        // A GIF is never made from another format (#131).
        ImageFormat::Gif => Err(cannot("GIF is not an output format")),
    }
}

/// A PNG or JPEG made ready for WebP or AVIF output: its pixels as RGBA8 turned upright, and
/// the color profile, EXIF and XMP that output carries. Convert and Fit under (#246) share it.
pub(crate) struct Upright {
    pub(crate) image: DecodedImage,
    icc: Option<Vec<u8>>,
    pub(crate) exif: Option<Vec<u8>>,
    xmp: Option<Vec<u8>>,
}

impl Upright {
    /// From a stripped PNG or JPEG, in `source`.
    pub(crate) fn of(input: &[u8], source: ImageFormat) -> Result<Self, EngineError> {
        let (image, icc, exif) = upright_rgba(input, source)?;
        // Upright as the EXIF is: WebP and AVIF output never asks a viewer to turn it.
        let xmp = metadata::xmp(source, input).map(|xmp| metadata::upright_xmp(&xmp));
        Ok(Self {
            image,
            icc,
            exif,
            xmp,
        })
    }

    /// A WebP encode of `image` (these pixels, or a smaller size of them) with the color
    /// profile, EXIF and XMP.
    pub(crate) fn webp(&self, output: &[u8], image: &DecodedImage) -> Result<Vec<u8>, EngineError> {
        let (icc, exif, xmp) = (
            self.icc.as_deref(),
            self.exif.as_deref(),
            self.xmp.as_deref(),
        );
        if icc.is_none() && exif.is_none() && xmp.is_none() {
            return Ok(output.to_vec());
        }
        let alpha = image.rgba.as_chunks::<4>().0.iter().any(|p| p[3] != 255);
        webp::with_metadata(output, icc, exif, xmp, image.width, image.height, alpha)
            .ok_or_else(|| cannot("the color profile, EXIF or XMP could not be added to the WebP"))
    }

    /// An AVIF encode, which carries the EXIF already, with the color profile and the XMP.
    pub(crate) fn avif(&self, output: Vec<u8>) -> Result<Vec<u8>, EngineError> {
        let output = match &self.icc {
            Some(icc) => avif::with_icc(&output, icc)
                .ok_or_else(|| cannot("the color profile could not be added to the AVIF"))?,
            None => output,
        };
        // ravif writes no XMP itself.
        match &self.xmp {
            Some(xmp) => avif::with_xmp(&output, xmp)
                .ok_or_else(|| cannot("the XMP could not be added to the AVIF")),
            None => Ok(output),
        }
    }
}

/// Pixels as RGBA8, an ICC profile and an EXIF block.
type Decoded = (DecodedImage, Option<Vec<u8>>, Option<Vec<u8>>);

/// The pixels of a PNG or JPEG as RGBA8 turned upright by its EXIF orientation, its ICC profile
/// when it describes color pixels, and its EXIF with the orientation set to 1
/// ([`metadata::upright_exif`]), for WebP and AVIF output to carry.
fn upright_rgba(input: &[u8], source: ImageFormat) -> Result<Decoded, EngineError> {
    let (image, icc, exif) = rgba(input, source)?;
    let orientation = exif.as_deref().and_then(metadata::exif_orientation);
    let image = match orientation {
        Some(orientation) => turn_upright(image, orientation),
        None => image,
    };
    Ok((image, icc, exif.as_deref().and_then(metadata::upright_exif)))
}

/// Turns pixels by an EXIF orientation (2 to 8), so they show as they are meant to with no
/// orientation: the inverse of what the orientation tells a viewer to do.
fn turn_upright(image: DecodedImage, orientation: u16) -> DecodedImage {
    let (w, h) = (image.width as usize, image.height as usize);
    let swaps = orientation >= 5;
    let (out_w, out_h) = if swaps { (h, w) } else { (w, h) };
    // For each pixel of the upright image, the pixel of the stored one it shows.
    let source = |x: usize, y: usize| match orientation {
        2 => (w - 1 - x, y),
        3 => (w - 1 - x, h - 1 - y),
        4 => (x, h - 1 - y),
        5 => (y, x),
        6 => (y, h - 1 - x),
        7 => (w - 1 - y, h - 1 - x),
        8 => (w - 1 - y, x),
        _ => (x, y),
    };
    let pixels = image.rgba.as_chunks::<4>().0;
    let mut rgba = Vec::with_capacity(image.rgba.len());
    for y in 0..out_h {
        for x in 0..out_w {
            let (sx, sy) = source(x, y);
            rgba.extend_from_slice(&pixels[sy * w + sx]);
        }
    }
    DecodedImage {
        width: out_w as u32,
        height: out_h as u32,
        rgba,
    }
}

/// The pixels of a PNG or JPEG as RGBA8, its ICC profile when it describes color pixels, and
/// its EXIF block (a TIFF file), as the stripped input has them.
fn rgba(input: &[u8], source: ImageFormat) -> Result<Decoded, EngineError> {
    let color = |profile: &Vec<u8>| profile_fits(profile, false);
    if source == ImageFormat::Png {
        let (image, facts) = decode_png(input)?;
        return Ok((image, facts.icc_profile.filter(color), facts.exif));
    }
    let decoded = jpeg::decode_jpeg(input)?;
    // The decoder's RGB for CMYK and YCCK is only approximate, as in `jpeg::optimize`.
    if !matches!(
        decoded.input_colorspace,
        ColorSpace::Luma | ColorSpace::YCbCr | ColorSpace::RGB
    ) {
        return Err(cannot("CMYK JPEGs are not converted"));
    }
    let image = DecodedImage {
        width: decoded.width,
        height: decoded.height,
        rgba: rgb_to_rgba(&decoded.rgb),
    };
    let segments = metadata::jpeg_metadata_segments(input);
    let exif = segments.iter().find_map(|(marker, data)| {
        (*marker == 0xE1)
            .then(|| data.strip_prefix(EXIF_TAG))
            .flatten()
            .map(<[u8]>::to_vec)
    });
    Ok((image, icc_profile(&segments).filter(color), exif))
}

/// What a lossy search for WebP or AVIF found.
struct Lossy {
    /// The smallest output that meets the target.
    passed: Option<Vec<u8>>,
    /// When nothing passed, the output at the highest quality the search made, scored or not.
    highest: Option<Vec<u8>>,
}

/// The lossy search for an encoder that takes RGBA8 and a quality, scored with alpha, in sRGB
/// when `profile` is another color space. `step` is the encoder's, to estimate one encode.
#[allow(clippy::too_many_arguments)]
fn lossy_search(
    image: &DecodedImage,
    profile: Option<&[u8]>,
    range: std::ops::RangeInclusive<u8>,
    last_resort: Option<u8>,
    target: f64,
    step: Step,
    deadline: &Deadline,
    encode: impl Fn(&[u8], u32, u32, u8) -> Option<Vec<u8>> + Sync,
    decode: impl Fn(&[u8]) -> Option<Vec<u8>>,
) -> Lossy {
    let DecodedImage {
        width,
        height,
        rgba,
    } = image;
    let pixels = u64::from(*width) * u64::from(*height);
    let qualities = quality_search::Qualities {
        range,
        last_resort,
        pixels,
        encode: estimate(step, pixels),
    };
    let (search, highest) = quality_search::search(
        qualities,
        target,
        usize::MAX,
        deadline,
        |quality| encode(rgba, *width, *height, quality),
        || Scorer::for_rgba(rgba, *width, *height, profile, deadline),
        |scorer, bytes| scorer.score_rgba(&decode(bytes)?, deadline),
    );
    let passed = search
        .candidates
        .into_iter()
        .map(|c| c.bytes)
        .min_by_key(Vec::len);
    Lossy { passed, highest }
}

/// A photo that ran out of time gets the highest lossy quality the search uses, as JPEG does,
/// rather than a lossless file many times larger that also takes time to make.
fn to_webp(
    image: &DecodedImage,
    profile: Option<&[u8]>,
    target: Option<f64>,
    encoder: webp::LossyEncoder,
    deadline: &Deadline,
) -> Result<Vec<u8>, EngineError> {
    let content = content::classify(&image.rgba, 4, image.width, image.height);
    if let (Some(target), ContentKind::Photo) = (target, content) {
        let lossy = |rgba: &[u8], width, height, quality| {
            webp::lossy(rgba, width, height, quality, encoder, deadline)
        };
        let found = lossy_search(
            image,
            profile,
            webp::LOSSY_QUALITIES,
            None,
            target,
            Step::WebpEncode,
            deadline,
            lossy,
            webp::decode,
        );
        if let Some(passed) = found.passed {
            return Ok(passed);
        }
        if let (true, Some(highest)) = (deadline.cut_short(), found.highest) {
            return Ok(highest);
        }
    }
    webp::lossless(&image.rgba, image.width, image.height, deadline)
        .ok_or_else(|| cannot("the WebP encoder failed"))
}

fn to_avif(
    image: &DecodedImage,
    profile: Option<&[u8]>,
    exif: Option<&[u8]>,
    target: Option<f64>,
    deadline: &Deadline,
) -> Result<Vec<u8>, EngineError> {
    let encode =
        |rgba: &[u8], width, height, quality| avif::encode(rgba, width, height, quality, exif);
    let found = target.map(|target| {
        lossy_search(
            image,
            profile,
            avif::QUALITIES,
            Some(avif::QUALITY_TOP),
            target,
            Step::AvifEncode,
            deadline,
            encode,
            avif::decode,
        )
    });
    match found {
        Some(Lossy {
            passed: Some(output),
            ..
        })
        | Some(Lossy {
            highest: Some(output),
            ..
        }) => Some(output),
        // Lossless, or the search made nothing at all.
        _ => encode(
            &image.rgba,
            image.width,
            image.height,
            *avif::QUALITIES.end(),
        ),
    }
    .ok_or_else(|| cannot("the AVIF encoder failed"))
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
    encoder: JpegEncoder,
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
            facts.icc_profile.as_deref(),
            target,
            usize::MAX,
            encoder,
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
    let pixels = u64::from(width) * u64::from(height);
    let speed = fallback_speed(deadline, pixels);
    let encoded = encode_at(&image, QUALITY_MAX, &markers, speed, encoder, deadline);
    encoded.map_err(|_| cannot("the JPEG encoder failed"))
}

/// How `png_to_jpeg` makes its fallback JPEG of `pixels` pixels, which it must make, budget or
/// not. Up to 6K, the full encode, as before #10. Above, when the full encode could end more
/// than the slack past the budget (near 100 MP it takes 2 to 4.3 s on noise), the fast one at
/// the same quality (about a third of the time, a larger file) keeps the conversion inside the
/// app's limit.
fn fallback_speed(deadline: &Deadline, pixels: u64) -> EncodeSpeed {
    if pixels <= SIX_K_PIXELS
        || deadline.would_end_within_slack(estimate(Step::JpegFallback, pixels))
    {
        EncodeSpeed::Full
    } else {
        EncodeSpeed::Fast
    }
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
    pure_rust_png: bool,
    own_png_quantizer: bool,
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
    let segments = metadata::jpeg_metadata_segments(input);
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
    let best = png_search::optimize(&plain, target, pure_rust_png, own_png_quantizer, deadline)?
        .candidates
        .into_iter()
        .map(|c| c.bytes)
        .min_by_key(Vec::len);
    Ok(match best {
        Some(best) if best.len() < plain.len() => best,
        _ => plain,
    })
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use super::fallback_speed;
    use crate::budget::{Deadline, SIX_K_PIXELS};
    use crate::jpeg_encode::EncodeSpeed;

    /// Up to 6K the fallback is the full encode, as before #10, even when the search already
    /// ran well past the budget: results up to 6K do not change.
    #[test]
    fn up_to_6k_the_fallback_is_the_full_encode_even_after_the_search_overran() {
        let overrun = Deadline::overrun_by(Duration::from_millis(2500));
        assert_eq!(fallback_speed(&overrun, SIX_K_PIXELS), EncodeSpeed::Full);
    }

    /// At 100 MP the full encode could end past the slack whatever the decode left of the
    /// budget, even all of it.
    #[test]
    fn at_100_mp_the_fallback_is_the_fast_encode_even_with_the_whole_budget_left() {
        let whole = Deadline::new(Some(Duration::from_secs(1)));
        assert_eq!(fallback_speed(&whole, crate::MAX_PIXELS), EncodeSpeed::Fast);
    }

    /// Just above 6K the full encode ends well within the slack.
    #[test]
    fn just_above_6k_the_fallback_is_the_full_encode() {
        let left = Deadline::new(Some(Duration::from_millis(500)));
        assert_eq!(
            fallback_speed(&left, SIX_K_PIXELS + 6016),
            EncodeSpeed::Full
        );
    }
}
