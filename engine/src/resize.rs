//! Downscaling (#116): the capsule's minus button makes the result smaller in pixels. The engine
//! resizes the input's pixels with a Lanczos filter, then runs the usual search on the smaller
//! image, in the input's format, so the output meets the preset against the resized pixels.

use rayon::prelude::*;

use crate::budget::Deadline;
use crate::jpeg::{self, QUALITY_MAX};
use crate::jpeg_encode::{EncodeSpeed, Image, JpegEncoder, encode_at};
use crate::{
    DecodedImage, EngineError, ImageFormat, OptimizeOptions, decode_png, input_format, metadata,
    png_search, rgb_to_rgba,
};
use zune_jpeg::zune_core::colorspace::ColorSpace;

/// How [`crate::optimize_resized`] resizes an image.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum Resize {
    /// Each side at `percent` of the input's, 1 to 100, rounded to the nearest pixel and at
    /// least 1 pixel.
    Scale { percent: u8 },
}

/// What [`crate::optimize_resized`] made.
#[derive(Debug, Clone, uniffi::Record)]
pub struct ResizedImage {
    pub bytes: Vec<u8>,
    /// The output's size as it shows: with an EXIF orientation that turns the image a quarter
    /// turn, the stored width and height swapped.
    pub width: u32,
    pub height: u32,
}

/// The number of lobes of the Lanczos window: Lanczos3, the usual choice for photos and
/// screenshots alike.
const LOBES: f64 = 3.0;

/// Output rows per parallel band. Each band resizes the input rows it needs across once.
const BAND_ROWS: usize = 64;

pub(crate) fn optimize_resized(
    input: Vec<u8>,
    resize: Resize,
    options: OptimizeOptions,
) -> Result<ResizedImage, EngineError> {
    let Resize::Scale { percent } = resize;
    if !(1..=100).contains(&percent) {
        return Err(cannot("the scale must be 1 to 100 percent"));
    }
    let format = input_format(&input)?;
    if metadata::is_hdr(format, &input) {
        return Err(cannot("it is an HDR image"));
    }
    let deadline = Deadline::new(options.time_budget_ms.map(std::time::Duration::from_millis));
    let target = options.quality.min_score();
    // The metadata the policy removes goes first; the rest is carried into the output.
    let stripped = metadata::strip(format, &input, options.metadata)?;
    let source = stripped.as_deref().unwrap_or(&input);
    let scaled = |side: u32| (u64::from(side) * u64::from(percent) + 50) / 100;
    let size =
        |width: u32, height: u32| (scaled(width).max(1) as u32, scaled(height).max(1) as u32);
    let (bytes, stored) = match format {
        ImageFormat::Png => {
            let (image, facts) = decode_png(source)?;
            if facts.animated {
                return Err(cannot("it is an animated image"));
            }
            let (width, height) = size(image.width, image.height);
            let resized = lanczos(&image, width, height);
            drop(image);
            let plain = plain_png(source, resized)?;
            let best = png_search::optimize(
                &plain,
                target,
                options.pure_rust_png,
                options.own_png_quantizer,
                &deadline,
            )?
            .candidates
            .into_iter()
            .map(|c| c.bytes)
            .min_by_key(Vec::len);
            let bytes = match best {
                Some(best) if best.len() < plain.len() => best,
                _ => plain,
            };
            (bytes, (width, height))
        }
        _ => {
            let decoded = jpeg::decode_jpeg(source)?;
            // The decoder's RGB for CMYK and YCCK is only approximate, as in `jpeg::optimize`.
            let gray = match decoded.input_colorspace {
                ColorSpace::Luma => true,
                ColorSpace::YCbCr | ColorSpace::RGB => false,
                _ => return Err(cannot("CMYK JPEGs are not resized")),
            };
            let image = DecodedImage {
                width: decoded.width,
                height: decoded.height,
                rgba: rgb_to_rgba(&decoded.rgb),
            };
            drop(decoded);
            let (width, height) = size(image.width, image.height);
            let resized = lanczos(&image, width, height);
            drop(image);
            let rgb = rgb_of(&resized.rgba);
            // Every metadata segment the policy keeps, the color profile and EXIF among them.
            let segments = metadata::jpeg_metadata_segments(source);
            let encoder = JpegEncoder::new(options.pure_rust_jpeg);
            let bytes = jpeg_of(
                &rgb, width, height, gray, &segments, target, encoder, &deadline,
            )?;
            (bytes, (width, height))
        }
    };
    let quarter_turn = exif(format, &bytes)
        .and_then(|exif| metadata::exif_orientation(&exif))
        .is_some_and(|orientation| orientation >= 5);
    let (width, height) = if quarter_turn {
        (stored.1, stored.0)
    } else {
        stored
    };
    Ok(ResizedImage {
        bytes,
        width,
        height,
    })
}

/// RGBA8 pixels as RGB8: the alpha dropped.
pub(crate) fn rgb_of(rgba: &[u8]) -> Vec<u8> {
    rgba.as_chunks::<4>()
        .0
        .iter()
        .flat_map(|&[r, g, b, _]| [r, g, b])
        .collect()
}

/// The smallest JPEG of these pixels that meets `target`; at Lossless, or when nothing passes,
/// the highest quality the search uses, as a conversion to JPEG makes it.
#[allow(clippy::too_many_arguments)]
fn jpeg_of(
    rgb: &[u8],
    width: u32,
    height: u32,
    gray: bool,
    segments: &[(u8, Vec<u8>)],
    target: Option<f64>,
    encoder: JpegEncoder,
    deadline: &Deadline,
) -> Result<Vec<u8>, EngineError> {
    let profile = jpeg::icc_profile(segments);
    let best = target.and_then(|target| {
        jpeg::search(
            rgb,
            width,
            height,
            gray,
            segments,
            profile.as_deref(),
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
        pixels: if gray { &luma } else { rgb },
        width,
        height,
        gray,
    };
    encode_at(
        &image,
        QUALITY_MAX,
        segments,
        EncodeSpeed::Full,
        encoder,
        deadline,
    )
    .map_err(|_| cannot("the JPEG encoder failed"))
}

/// The resized pixels as a PNG with `source`'s ancillary chunks (its color profile and the
/// metadata the policy keeps), quickly compressed: the PNG search compresses it properly.
pub(crate) fn plain_png(source: &[u8], image: DecodedImage) -> Result<Vec<u8>, EngineError> {
    let failed = || cannot("the PNG encoder failed");
    let mut raw = oxipng::RawImage::new(
        image.width,
        image.height,
        oxipng::ColorType::RGBA,
        oxipng::BitDepth::Eight,
        image.rgba,
    )
    .map_err(|_| failed())?;
    for (name, data) in png_search::ancillary_chunks(source) {
        raw.add_png_chunk(name, data);
    }
    raw.create_optimized_png(&oxipng::Options::from_preset(0))
        .map_err(|_| failed())
}

/// The EXIF block (a TIFF file) of the output, to read its orientation.
fn exif(format: ImageFormat, bytes: &[u8]) -> Option<Vec<u8>> {
    match format {
        ImageFormat::Png => png::Decoder::new(std::io::Cursor::new(bytes))
            .read_info()
            .ok()?
            .info()
            .exif_metadata
            .as_ref()
            .map(|exif| exif.to_vec()),
        _ => metadata::jpeg_metadata_segments(bytes)
            .into_iter()
            .find_map(|(marker, data)| {
                (marker == 0xE1)
                    .then(|| data.strip_prefix(metadata::EXIF_TAG).map(<[u8]>::to_vec))
                    .flatten()
            }),
    }
}

fn cannot(reason: &str) -> EngineError {
    EngineError::CannotResize {
        reason: reason.into(),
    }
}

/// The Lanczos3 kernel.
fn kernel(x: f64) -> f64 {
    if x == 0.0 {
        return 1.0;
    }
    if x.abs() >= LOBES {
        return 0.0;
    }
    let px = std::f64::consts::PI * x;
    LOBES * px.sin() * (px / LOBES).sin() / (px * px)
}

/// The input pixels one output pixel along a side is made of: the first, and the weight of
/// each from it, adding up to 1.
struct Taps {
    start: usize,
    weights: Vec<f32>,
}

/// The taps of each output pixel along a side of `input` pixels made into `output`. When
/// downscaling, the kernel is stretched by the scale, so every input pixel counts.
fn taps(input: usize, output: usize) -> Vec<Taps> {
    let scale = input as f64 / output as f64;
    let stretch = scale.max(1.0);
    let support = LOBES * stretch;
    (0..output)
        .map(|i| {
            let center = (i as f64 + 0.5) * scale;
            let start = (center - support).floor().max(0.0) as usize;
            let end = ((center + support).ceil() as usize).min(input);
            let weights: Vec<f64> = (start..end)
                .map(|j| kernel((j as f64 + 0.5 - center) / stretch))
                .collect();
            let sum: f64 = weights.iter().sum();
            Taps {
                start,
                weights: weights.iter().map(|w| (w / sum) as f32).collect(),
            }
        })
        .collect()
}

/// Resizes RGBA8 pixels to `width` × `height` with a Lanczos3 filter, across then down. Colors
/// are weighted by their alpha (premultiplied), so a transparent pixel's color never bleeds into
/// its neighbors. Each band of output rows keeps only the input rows it needs, resized across,
/// so memory stays a few rows wide whatever the image's size.
pub(crate) fn lanczos(image: &DecodedImage, width: u32, height: u32) -> DecodedImage {
    let (in_width, in_height) = (image.width as usize, image.height as usize);
    let (out_width, out_height) = (width as usize, height as usize);
    let columns = taps(in_width, out_width);
    let rows = taps(in_height, out_height);
    let across = |y: usize| -> Vec<f32> {
        let row = &image.rgba[y * in_width * 4..(y + 1) * in_width * 4];
        let pixels = row.as_chunks::<4>().0;
        let mut out = vec![0.0; out_width * 4];
        for (x, tap) in columns.iter().enumerate() {
            let mut sum = [0.0f32; 4];
            for (pixel, &weight) in pixels[tap.start..].iter().zip(&tap.weights) {
                let alpha = f32::from(pixel[3]) * weight;
                sum[0] += f32::from(pixel[0]) * alpha;
                sum[1] += f32::from(pixel[1]) * alpha;
                sum[2] += f32::from(pixel[2]) * alpha;
                sum[3] += alpha;
            }
            out[x * 4..x * 4 + 4].copy_from_slice(&sum);
        }
        out
    };
    let mut rgba = vec![0u8; out_width * out_height * 4];
    rgba.par_chunks_mut(out_width * 4 * BAND_ROWS)
        .enumerate()
        .for_each(|(band, out)| {
            let mut cache: std::collections::VecDeque<Vec<f32>> = Default::default();
            let mut first = 0;
            for (row, out) in out.chunks_exact_mut(out_width * 4).enumerate() {
                let tap = &rows[band * BAND_ROWS + row];
                while first < tap.start && !cache.is_empty() {
                    cache.pop_front();
                    first += 1;
                }
                if cache.is_empty() {
                    first = tap.start;
                }
                while first + cache.len() < tap.start + tap.weights.len() {
                    cache.push_back(across(first + cache.len()));
                }
                for (x, pixel) in out.as_chunks_mut::<4>().0.iter_mut().enumerate() {
                    let mut sum = [0.0f32; 4];
                    for (line, &weight) in cache.iter().skip(tap.start - first).zip(&tap.weights) {
                        for (s, v) in sum.iter_mut().zip(&line[x * 4..x * 4 + 4]) {
                            *s += v * weight;
                        }
                    }
                    *pixel = unpremultiply(sum);
                }
            }
        });
    DecodedImage {
        width,
        height,
        rgba,
    }
}

/// A premultiplied sum back to RGBA8: color times alpha, and alpha, both on the 0 to 255 scale.
/// The color is divided by the alpha before it is clamped, so a kernel's overshoot at an edge
/// changes no flat color.
fn unpremultiply([r, g, b, alpha]: [f32; 4]) -> [u8; 4] {
    let a = alpha.round().clamp(0.0, 255.0) as u8;
    if a == 0 {
        return [0; 4];
    }
    let color = |c: f32| (c / alpha).round().clamp(0.0, 255.0) as u8;
    [color(r), color(g), color(b), a]
}
