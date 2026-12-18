//! Scrunch engine: decodes and optimizes image bytes. It never touches the clipboard or the
//! network. It opens no file of the user's: a PDF (#134) it reads and writes only through the
//! file descriptors it is given ([`shrink_pdf`]). The only files it opens are the scratch files
//! Ghostscript writes in the helper's temporary folder while it shrinks a PDF. Every input is
//! untrusted: the app calls the engine only from its sandboxed decoder helper, and the engine
//! rejects oversized images before it allocates their pixels.

uniffi::setup_scaffolding!();

/// The widest or tallest image the engine accepts.
pub const MAX_DIMENSION: u32 = 65_535;
/// The most pixels the engine accepts: 100 megapixels, 400 MB as RGBA8. This caps the helper's
/// memory, because macOS gives XPC services no reliable hard memory limit.
pub const MAX_PIXELS: u64 = 100_000_000;

mod audio;
mod avif;
mod budget;
mod color;
mod content;
mod convert;
mod fit;
mod foreign;
mod gif_encode;
mod gif_search;
mod hdr;
mod jpeg;
mod jpeg_encode;
mod metadata;
mod pdf;
mod png_search;
mod quality_search;
mod quantize;
mod resize;
mod score;
/// The integration tests' fixtures and helpers, for unit tests that need them.
#[cfg(test)]
#[path = "../tests/common/mod.rs"]
mod test_common;
mod webm;
mod webp;

use std::sync::Arc;

#[doc(hidden)]
pub use audio::fuzz_audio;
pub use audio::{AudioFile, AudioTags, Mp3Encoder, read_audio};
pub use budget::Cancellation;
use budget::Deadline;
pub use convert::convert;
#[doc(hidden)]
pub use foreign::search_foreign_from_bytes;
pub use foreign::{ForeignCodec, ForeignImage, ForeignSearch, search_foreign};
pub use gif_encode::{GIF_MAX_FRAME_RATE, GIF_MAX_SIDE, GifEncoder, GifPlan, gif_plan};
/// The most frames a GIF the engine reads may have; not a limit on the GIFs Convert to GIF writes.
#[doc(hidden)]
pub use gif_search::MAX_FRAMES as GIF_MAX_FRAMES;
use jpeg_encode::JpegEncoder;
#[doc(hidden)]
pub use pdf::fuzz_pdf_signature;
pub use pdf::{PdfFit, PdfOutcome, fit_pdf, shrink_pdf};
#[doc(hidden)]
pub use png_search::{compressions_running, palette_trial};
#[doc(hidden)]
pub use quantize::{Quantized, quantize};
pub use resize::{CropRect, Resize, ResizedImage, ShownSize};
pub use webm::{WebmEncoder, WebmFile, read_webm, webm_sample_rate};

/// The SSIMULACRA2 score [`Quality::Balanced`] must reach: the middle of the competitors' default
/// scores (78.2 to 82.0, #92), below the #29 calibration's 85.
pub const BALANCED_SCORE: f64 = 80.0;
/// The SSIMULACRA2 score [`Quality::Smallest`] must reach: small changes when zoomed in.
pub const SMALLEST_SCORE: f64 = 70.0;

/// How far the engine may change the pixels. Lossy output must score at least the target on
/// SSIMULACRA2 (100 = identical, 85 = no visible difference on screenshots, 80 = Balanced,
/// 70 = small changes when zoomed in).
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Enum)]
pub enum Quality {
    /// Pixel-identical output.
    Lossless,
    /// The default: SSIMULACRA2 of at least [`BALANCED_SCORE`].
    Balanced,
    /// SSIMULACRA2 of at least [`SMALLEST_SCORE`].
    Smallest,
    /// An explicit SSIMULACRA2 target. 100 or more, or NaN, means lossless.
    Target { score: f64 },
}

impl Quality {
    /// The SSIMULACRA2 score lossy output must reach, or None for lossless only.
    fn min_score(self) -> Option<f64> {
        let score = match self {
            Quality::Lossless => return None,
            Quality::Balanced => BALANCED_SCORE,
            Quality::Smallest => SMALLEST_SCORE,
            Quality::Target { score } => score,
        };
        (score < 100.0).then_some(score)
    }

    /// The preset this quality reaches, for an encoder with a setting per preset rather than a
    /// score to search for: a Target score of 100 or more (or NaN) is Lossless, at least
    /// [`BALANCED_SCORE`] is Balanced, and anything lower is Smallest.
    pub(crate) fn preset(self) -> Preset {
        match self {
            Quality::Lossless => Preset::Lossless,
            Quality::Balanced => Preset::Balanced,
            Quality::Smallest => Preset::Smallest,
            Quality::Target { score } if score.is_nan() || score >= 100.0 => Preset::Lossless,
            Quality::Target { score } if score >= BALANCED_SCORE => Preset::Balanced,
            Quality::Target { .. } => Preset::Smallest,
        }
    }
}

/// The three presets of [`Quality`], with a Target score mapped to one ([`Quality::preset`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Preset {
    Lossless,
    Balanced,
    Smallest,
}

/// What the output keeps of the input's metadata (#10). Color data (ICC profiles, and the PNG
/// sRGB, gAMA, cHRM, cICP, mDCV and cLLI chunks) is not metadata and is always kept, and so is
/// the EXIF orientation, without which a photo would show rotated.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct MetadataPolicy {
    /// Removes where the image was made: the EXIF GPS data, and XMP that holds GPS data.
    #[uniffi(default = true)]
    pub remove_location: bool,
    /// Keeps every other kind of metadata: the rest of EXIF, XMP, IPTC, comments and PNG text
    /// and time chunks.
    #[uniffi(default = false)]
    pub keep_other: bool,
}

impl Default for MetadataPolicy {
    fn default() -> Self {
        Self {
            remove_location: true,
            keep_other: false,
        }
    }
}

/// Options for [`optimize`].
#[derive(Debug, Clone, uniffi::Record)]
pub struct OptimizeOptions {
    pub quality: Quality,
    /// Time budget in milliseconds. When it runs out, the engine starts no more trials and
    /// returns the best result found so far, or the input. A step already running (one encode
    /// or one score) is not interrupted, except the quality metric, which stops early; so the
    /// call can overrun by about one step. A later step of a kind starts only when it is
    /// expected to fit what is left, from how long the last one took. The first starts while
    /// any budget is left, unless its worst-case estimate from the pixel count would end more
    /// than 3 s past the budget (#40). A conversion's JPEG fallback, which is made whether or
    /// not budget is left, uses the encoder's faster settings above 6K when the full encode
    /// would end more than 3 s past the budget (#10). None means no budget.
    #[uniffi(default = None)]
    pub time_budget_ms: Option<u64>,
    /// What the output keeps of the input's metadata.
    #[uniffi(default)]
    pub metadata: MetadataPolicy,
    /// Shrinks an HDR JPEG and keeps it HDR ([`UnchangedReason::HdrShrunk`], #171). False, an
    /// HDR JPEG only has the metadata the policy removes blanked where it is, as before #171.
    /// [`convert()`] does not read it.
    #[uniffi(default = true)]
    pub shrink_hdr: bool,
    /// Pure-Rust PNG compression (#183): oxipng deflates with zenflate, in Rust, in place of C
    /// libdeflate. The PNG is byte-identical; the final search takes up to about a fifth longer,
    /// and a cancel stops a running compression at once, where libdeflate finishes it. The
    /// Advanced setting of that name, off by default. [`optimize_fast`] takes it as an argument.
    /// No default in the bindings, so every Swift caller passes the setting.
    pub pure_rust_png: bool,
    /// Lossy PNG palettes come from the engine's own quantizer (#184) instead of libimagequant.
    /// quantette still runs on opaque images, as with libimagequant. Off by default: a later
    /// change turns it on and removes libimagequant
    /// (docs/benchmarks/2026-12-05-own-quantizer.md). The Advanced setting "Own PNG quantizer".
    /// No default in the bindings, so every Swift caller passes the setting.
    pub own_png_quantizer: bool,
    /// Encodes lossy WebP with zenwebp, a pure-Rust encoder, instead of libwebp (#185): the
    /// "Pure-Rust WebP encoder" Advanced setting, off by default. Lossless WebP stays with
    /// libwebp either way: zenwebp missed the time bar there. Only [`convert()`] reads it, so
    /// the Swift conversion path passes the setting and `optimize` callers pass false. It has
    /// no UniFFI default, so every Swift caller names it.
    pub pure_rust_webp: bool,
    /// Encodes JPEG with zenjpeg, a pure-Rust encoder, instead of jpegli and mozjpeg (#186):
    /// the "Pure-Rust JPEG encoder" Advanced setting, off by default. It covers every JPEG
    /// encode: the quality search, an HDR JPEG's primary image and gain map, and a conversion to
    /// JPEG. The lossless rewrite stays with mozjpeg either way. [`optimize()`] and
    /// [`convert()`] read it; the fast tier never encodes. It has no UniFFI default, so every
    /// Swift caller names it.
    pub pure_rust_jpeg: bool,
}

impl Default for OptimizeOptions {
    fn default() -> Self {
        Self {
            quality: Quality::Balanced,
            time_budget_ms: None,
            metadata: MetadataPolicy::default(),
            shrink_hdr: true,
            pure_rust_png: false,
            own_png_quantizer: false,
            pure_rust_webp: false,
            pure_rust_jpeg: false,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ImageFormat {
    Png,
    Jpeg,
    /// Output only: [`convert()`] makes WebP, nothing decodes it.
    WebP,
    /// Output only: [`convert()`] makes AVIF, nothing decodes it.
    Avif,
    /// Input and output of [`optimize`] only (#131): a GIF stays a GIF, every frame kept.
    Gif,
}

/// What an image shows, from its pixels (#6). It picks the encoder within a format: lossless for
/// graphics, lossy for photos, where the format has both.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ContentKind {
    /// Screenshots, UI, text and charts: few exact colors and sharp edges. Mixed images where
    /// these cover most of the image, and text-heavy ones, are graphics too.
    Graphic,
    /// Photos, and mixed images that are mostly photo.
    Photo,
}

/// Why [`optimize`] returned the input unchanged.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum UnchangedReason {
    /// Nothing smaller meets the quality target.
    AlreadyOptimal,
    /// The time budget ran out before anything smaller was found.
    OutOfTime,
    /// The encoder failed (for JPEG, jpegli and the mozjpeg fallback both) before anything
    /// smaller was found.
    EncodeFailed,
    /// An HDR JPEG, and the output is still HDR. Set with `changed` false when the input
    /// stays; with `changed` true when the metadata the policy removes was blanked where it is,
    /// at the same size: the fast tier, a file the final tier cannot split and rebuild, or
    /// [`OptimizeOptions::shrink_hdr`] off.
    Hdr,
    /// An HDR JPEG whose final tier re-encoded its primary image and gain map into a smaller
    /// file that is still HDR (#171). Set with `changed` true.
    HdrShrunk,
    /// An HDR JPEG whose metadata the policy removes took with it what makes the image HDR: a
    /// gain map that cannot be read, which was zeroed whole, or gain map metadata in a block
    /// that had to be blanked whole. The output, at the same size, shows as SDR. Set with
    /// `changed` true.
    HdrFlattened,
}

/// What [`optimize`] did.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct OptimizeReport {
    pub input_size: u64,
    pub output_size: u64,
    /// The output is in the input's format.
    pub format: ImageFormat,
    /// SSIMULACRA2 score of the output against the input; 100 when the pixels are identical.
    pub score: f64,
    /// False when the output is the input, byte for byte.
    pub changed: bool,
    /// Why the output is not a smaller image: set when `changed` is false. [`UnchangedReason::Hdr`]
    /// is set even when `changed` is true: the output is an HDR JPEG at the same size, with its
    /// metadata blanked. [`UnchangedReason::HdrShrunk`] and [`UnchangedReason::HdrFlattened`] are
    /// set only with `changed` true: a smaller HDR JPEG, and a blanking that also took the HDR.
    pub unchanged_reason: Option<UnchangedReason>,
    /// What the input shows. Set by [`optimize`]; the fast tier does not classify.
    pub content: Option<ContentKind>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct OptimizeResult {
    pub bytes: Vec<u8>,
    pub report: OptimizeReport,
    /// The input has a pixel that is not fully opaque, so it cannot become a JPEG. Read from the
    /// pixels the optimization decodes anyway, so the app needs no decode of its own. Always
    /// false for a JPEG.
    pub transparent: bool,
}

/// An encoded candidate and its score against the input. Public only for
/// [`palette_trial`] (#29).
#[doc(hidden)]
pub struct Candidate {
    pub bytes: Vec<u8>,
    pub score: f64,
}

/// What a format's search found within the budget.
#[derive(Default)]
pub(crate) struct Search {
    pub candidates: Vec<Candidate>,
    /// An encode failed, so the search may have missed something smaller.
    pub encode_failed: bool,
    /// What the input shows, when the search decoded it.
    pub content: Option<ContentKind>,
    /// The input has a pixel that is not fully opaque.
    pub transparent: bool,
}

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum EngineError {
    #[error("input is not a valid PNG: {reason}")]
    InvalidPng { reason: String },
    #[error("input is not a valid JPEG: {reason}")]
    InvalidJpeg { reason: String },
    #[error("input is not a valid GIF: {reason}")]
    InvalidGif { reason: String },
    /// [`shrink_pdf`] could not read or write the PDF (#134).
    #[error("cannot shrink the PDF: {reason}")]
    InvalidPdf { reason: String },
    /// A sound file (#139) whose container is not valid, or that LAME cannot encode.
    #[error("input is not a valid sound file: {reason}")]
    InvalidAudio { reason: String },
    #[error("input is not an image format the engine decodes")]
    UnsupportedFormat,
    #[error("image is {width}x{height}, larger than the engine accepts")]
    ImageTooLarge { width: u32, height: u32 },
    /// [`convert()`] cannot make this image in the asked format.
    #[error("cannot convert the image: {reason}")]
    CannotConvert { reason: String },
    /// [`optimize_resized`] cannot resize this image.
    #[error("cannot resize the image: {reason}")]
    CannotResize { reason: String },
    /// Pixels handed to [`search_foreign`] do not match their size.
    #[error("the image is not valid: {reason}")]
    InvalidImage { reason: String },
    /// A video's frames could not become a GIF (#126): gifski failed, or the frames or the
    /// plan were not what [`GifEncoder`] takes.
    #[error("cannot make the GIF: {reason}")]
    CannotMakeGif { reason: String },
    /// A video's frames and sound could not become a WebM (#130): rav1e, libopus or the muxer
    /// failed, or the frames or the sound were not what [`WebmEncoder`] takes.
    #[error("cannot make the WebM: {reason}")]
    CannotMakeWebm { reason: String },
    /// The work was cancelled: the [`Cancellation`] it was given was cancelled.
    #[error("cancelled")]
    Cancelled,
}

/// Decoded pixels: 8-bit RGBA, unpremultiplied, rows top to bottom with no padding.
#[derive(Debug, Clone, uniffi::Record)]
pub struct DecodedImage {
    pub width: u32,
    pub height: u32,
    pub rgba: Vec<u8>,
}

const PNG_SIGNATURE: &[u8] = b"\x89PNG\r\n\x1a\n";

/// Decodes the first frame of an image to RGBA8. PNG and JPEG; the format is detected from the
/// bytes, so more decoders can be added here.
#[uniffi::export]
pub fn decode(input: Vec<u8>) -> Result<DecodedImage, EngineError> {
    if input.starts_with(PNG_SIGNATURE) {
        Ok(decode_png(&input)?.0)
    } else if input.starts_with(jpeg::JPEG_SIGNATURE) {
        let jpeg = jpeg::decode_jpeg(&input)?;
        Ok(DecodedImage {
            width: jpeg.width,
            height: jpeg.height,
            rgba: rgb_to_rgba(&jpeg.rgb),
        })
    } else {
        Err(EngineError::UnsupportedFormat)
    }
}

/// RGB8 pixels as RGBA8, opaque.
pub(crate) fn rgb_to_rgba(rgb: &[u8]) -> Vec<u8> {
    rgb.as_chunks::<3>()
        .0
        .iter()
        .flat_map(|&[r, g, b]| [r, g, b, 255])
        .collect()
}

pub(crate) fn check_size(width: u32, height: u32) -> Result<(), EngineError> {
    if width > MAX_DIMENSION
        || height > MAX_DIMENSION
        || u64::from(width) * u64::from(height) > MAX_PIXELS
    {
        return Err(EngineError::ImageTooLarge { width, height });
    }
    Ok(())
}

fn invalid_png(error: png::DecodingError) -> EngineError {
    EngineError::InvalidPng {
        reason: error.to_string(),
    }
}

/// Reads the PNG up to its pixel data: checks the image size against the limits before
/// anything is allocated for pixels, and rejects what the decoder cannot handle safely.
fn png_reader(
    input: &[u8],
    transformations: png::Transformations,
) -> Result<png::Reader<std::io::Cursor<&[u8]>>, EngineError> {
    // `Limits` caps what the decoder allocates for chunks such as ICC profiles and text.
    let mut decoder =
        png::Decoder::new_with_limits(std::io::Cursor::new(input), png::Limits::default());
    let header = decoder.read_header_info().map_err(invalid_png)?;
    check_size(header.width, header.height)?;
    decoder.set_transformations(transformations);
    let reader = decoder.read_info().map_err(invalid_png)?;
    // png 0.18.1 panics expanding a palette whose length is not a multiple of 3 (found by
    // fuzzing). The PNG spec forbids such a palette, so reject it first.
    if reader
        .info()
        .palette
        .as_ref()
        .is_some_and(|p| p.len() % 3 != 0)
    {
        return Err(EngineError::InvalidPng {
            reason: "PLTE length is not a multiple of 3".into(),
        });
    }
    Ok(reader)
}

/// What the lossy search needs to know about a PNG besides its pixels.
pub(crate) struct PngFacts {
    /// An APNG: the lossy search only handles the first frame.
    pub animated: bool,
    /// More than 8 bits per channel: quantizing to 8-bit palettes would lose them unmeasured.
    pub sixteen_bit: bool,
    /// The ICC profile for the image's colors, to carry into another format and to score in
    /// sRGB: the iCCP chunk's, or one made from cICP or gAMA and cHRM ([`color::png_profile`]).
    pub icc_profile: Option<Vec<u8>>,
    /// The eXIf chunk (orientation among others), to carry into another format.
    pub exif: Option<Vec<u8>>,
}

/// Decodes the first frame to RGBA8 with the pure-Rust decoder and reads the rest of the file
/// through IEND, so every chunk's CRC is checked. oxipng inflates with C code (libdeflate), so
/// it only ever sees bytes that pass this.
pub(crate) fn decode_png(input: &[u8]) -> Result<(DecodedImage, PngFacts), EngineError> {
    let mut reader = png_reader(
        input,
        png::Transformations::normalize_to_color8() | png::Transformations::ALPHA,
    )?;
    let facts = PngFacts {
        animated: reader.info().animation_control.is_some(),
        sixteen_bit: reader.info().bit_depth == png::BitDepth::Sixteen,
        icc_profile: color::png_profile(reader.info()),
        exif: reader.info().exif_metadata.as_ref().map(|e| e.to_vec()),
    };
    let size = reader
        .output_buffer_size()
        .ok_or(EngineError::ImageTooLarge {
            width: reader.info().width,
            height: reader.info().height,
        })?;
    // One allocation, big enough for RGBA even when the decoder writes gray + alpha.
    let pixels = reader.info().width as usize * reader.info().height as usize;
    let mut rgba = Vec::with_capacity(size.max(pixels * 4));
    rgba.resize(size, 0);
    let frame = reader.next_frame(&mut rgba).map_err(invalid_png)?;
    match frame.color_type {
        png::ColorType::Rgba => rgba.truncate(frame.buffer_size()),
        png::ColorType::GrayscaleAlpha => {
            // Expand in place, last pixel first, so no pixel is overwritten before it is read.
            let count = frame.width as usize * frame.height as usize;
            rgba.resize(count * 4, 0);
            for i in (0..count).rev() {
                let (gray, alpha) = (rgba[2 * i], rgba[2 * i + 1]);
                rgba[4 * i..4 * i + 4].copy_from_slice(&[gray, gray, gray, alpha]);
            }
        }
        other => {
            return Err(EngineError::InvalidPng {
                reason: format!("unexpected output color type {other:?}"),
            });
        }
    }
    reader.finish().map_err(invalid_png)?;
    let image = DecodedImage {
        width: frame.width,
        height: frame.height,
        rgba,
    };
    Ok((image, facts))
}

/// Finds the smallest output, in the input's format, that meets `options.quality`, keeping the
/// metadata `options.metadata` keeps. Never returns anything larger than the input: when nothing
/// smaller passes, the output is the input, without the metadata the policy removes, and when
/// the policy removes nothing either, the report says why the input stays.
///
/// A GIF (#131), animated or not, stays a GIF with every frame, its delay, the loop count and
/// transparency.
///
/// An HDR PNG gets lossless compression only. An HDR JPEG has its primary image and gain map
/// re-encoded and stays HDR ([`UnchangedReason::HdrShrunk`]); when that is not possible, not
/// smaller, or [`OptimizeOptions::shrink_hdr`] is off, it stays as it is, but for the metadata
/// the policy removes, blanked where it is ([`UnchangedReason::Hdr`]). An
/// error when the policy removes metadata and the file's structure cannot be read to remove it.
#[uniffi::export]
pub fn optimize(input: Vec<u8>, options: OptimizeOptions) -> Result<OptimizeResult, EngineError> {
    optimize_cancellable(input, options, Cancellation::new())
}

/// Like [`optimize`], but `cancellation` can end the search early from another thread (#28).
/// A cancelled search returns the input unchanged, out of time, whatever it found so far: the
/// caller no longer wants it. An HDR JPEG with [`OptimizeOptions::shrink_hdr`] off has no search
/// to cancel and is blanked in place as [`optimize`] says.
#[uniffi::export]
pub fn optimize_cancellable(
    input: Vec<u8>,
    options: OptimizeOptions,
    cancellation: Arc<Cancellation>,
) -> Result<OptimizeResult, EngineError> {
    let deadline = Deadline::cancellable(
        options.time_budget_ms.map(std::time::Duration::from_millis),
        cancellation,
    );
    let target = options.quality.min_score();
    if gif_search::is_gif(&input) {
        let search = gif_search::optimize(&input, target, options.metadata, &deadline)?;
        return Ok(smallest(input, None, ImageFormat::Gif, search, &deadline));
    }
    let format = input_format(&input)?;
    let hdr = metadata::is_hdr(format, &input);
    let jpeg_encoder = JpegEncoder::new(options.pure_rust_jpeg);
    if hdr && format == ImageFormat::Jpeg {
        let shrunk = options
            .shrink_hdr
            .then(|| hdr::shrink(&input, target, options.metadata, jpeg_encoder, &deadline))
            .flatten();
        let Some(shrunk) = shrunk else {
            // With HDR shrinking off, a cancel changes nothing, as before #171.
            if options.shrink_hdr && deadline.cancelled() {
                return Ok(cancelled(input, format));
            }
            return Ok(hdr_jpeg(input, options.metadata));
        };
        let search = Search {
            content: shrunk.content,
            ..Search::default()
        };
        return Ok(result(
            input.len() as u64,
            shrunk.bytes,
            format,
            shrunk.score,
            true,
            Some(UnchangedReason::HdrShrunk),
            &search,
        ));
    }
    let stripped = metadata::strip(format, &input, options.metadata)?;
    let source = stripped.as_deref().unwrap_or(&input);
    let search = match format {
        // Palettes are 8-bit: an HDR PNG is only compressed losslessly.
        ImageFormat::Png => png_search::optimize(
            source,
            target.filter(|_| !hdr),
            options.pure_rust_png,
            options.own_png_quantizer,
            &deadline,
        )?,
        _ => jpeg::optimize(source, target, jpeg_encoder, &deadline)?,
    };
    Ok(smallest(input, stripped, format, search, &deadline))
}

/// How [`fit_under`] ended (#121).
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FitOutcome {
    /// The output is at or under the limit. `downscaled` when it took a smaller size: the
    /// lowest quality in the format was still too large at full size.
    Fitted { downscaled: bool },
    /// The input is already at or under the limit, and the preset leaves it as it is; it stays
    /// as it is.
    UnderLimit,
    /// Nothing fits: not the lowest quality, not the smallest size the engine makes, nor an HDR
    /// image, which keeps its quality and size so it stays HDR. The input stays as it is.
    DoesNotFit,
    /// The cancellation ended the search; the input stays as it is.
    Cancelled,
}

/// What [`fit_under`] gives: the output, or the input when it stays, and how it ended.
#[derive(Debug, Clone, uniffi::Record)]
pub struct FitResult {
    pub bytes: Vec<u8>,
    pub outcome: FitOutcome,
}

/// Fit under (#121): the best output, in the input's format, of at most `max_bytes` bytes. It
/// is the preset's own result when that fits, even for an input already under the limit, as
/// the run that shrank it gave. Otherwise the quality goes lower: for a JPEG, the highest
/// encoder quality that fits; for a PNG, the lossy search at [`Quality::Smallest`]. Only when
/// the lowest quality is still too large does the image get smaller, in steps, each at the best
/// quality that fits, keeping its aspect ratio. The output keeps the metadata
/// `options.metadata` keeps, and the color profile. An input at or under the limit that the
/// preset leaves as it is stays as it is. `cancellation` ends the search from another thread;
/// then the input stays.
#[uniffi::export]
pub fn fit_under(
    input: Vec<u8>,
    max_bytes: u64,
    options: OptimizeOptions,
    cancellation: Arc<Cancellation>,
) -> Result<FitResult, EngineError> {
    let deadline = Deadline::cancellable(
        options.time_budget_ms.map(std::time::Duration::from_millis),
        cancellation,
    );
    fit::fit(input, max_bytes, options, &deadline)
}

/// [`fit_under`] in `format` (#246): the best output in `format` of at most `max_bytes` bytes,
/// from a PNG or JPEG. In the input's own format it is [`fit_under`]. To WebP or AVIF it is
/// the result as [`convert()`] makes it when that fits; otherwise the highest lossy quality in
/// that encoder's range that fits, at full size; and only when the lowest quality is still too
/// large, smaller sizes, as [`fit_under`] takes them. The output keeps what [`convert()`]'s
/// does: upright pixels, the color profile, and the metadata `options.metadata` keeps. An HDR
/// image does not fit, and the input stays as it is when nothing fits or on a cancel, which
/// the search checks between encodes. Under `options.time_budget_ms`, it tries a higher
/// quality only while the budget has room for one more encode. Refuses PNG and JPEG across
/// each other, and GIF.
#[uniffi::export]
pub fn fit_under_as(
    input: Vec<u8>,
    format: ImageFormat,
    max_bytes: u64,
    options: OptimizeOptions,
    cancellation: Arc<Cancellation>,
) -> Result<FitResult, EngineError> {
    let deadline = Deadline::cancellable(
        options.time_budget_ms.map(std::time::Duration::from_millis),
        cancellation,
    );
    fit::fit_as(input, format, max_bytes, options, &deadline)
}

/// Crops (#118) and downscales (#116) a PNG or JPEG, its longest side at most
/// `resize.max_side` (#119), then optimizes the smaller image as [`optimize`] does, in the
/// input's format: the output meets `options.quality` against the resized pixels, and keeps the
/// color profile, the EXIF orientation and the other metadata `options.metadata` keeps. The crop
/// is in the image as it shows, by its EXIF orientation; the stored pixels it covers are kept,
/// then resized with a Lanczos3 filter, and the orientation stays as it is. A JPEG is encoded
/// again whatever the preset: at Lossless, or when nothing passes, at the highest quality the
/// search uses. A 16-bit PNG comes out 8-bit. Refuses an HDR image, an animated PNG and a CMYK
/// JPEG rather than flatten them, a crop that is empty or not inside the image, a scale outside
/// 1 to 100 percent and a maximum size of 0: no upscaling.
#[uniffi::export]
pub fn optimize_resized(
    input: Vec<u8>,
    resize: Resize,
    options: OptimizeOptions,
) -> Result<ResizedImage, EngineError> {
    resize::optimize_resized(input, resize, options)
}

/// The size a PNG or JPEG shows at (#118), from its headers: the stored width and height,
/// swapped when its EXIF orientation turns it a quarter turn. A crop for
/// [`optimize_resized`] is in this size.
#[uniffi::export]
pub fn shown_size(input: Vec<u8>) -> Result<ShownSize, EngineError> {
    resize::shown_size(&input)
}

/// PNG or JPEG, from the first bytes; the engine decodes nothing else.
fn input_format(input: &[u8]) -> Result<ImageFormat, EngineError> {
    if input.starts_with(PNG_SIGNATURE) {
        Ok(ImageFormat::Png)
    } else if input.starts_with(jpeg::JPEG_SIGNATURE) {
        Ok(ImageFormat::Jpeg)
    } else {
        Err(EngineError::UnsupportedFormat)
    }
}

/// An HDR JPEG stays as it is ([`UnchangedReason::Hdr`]): the fast tier, and the final tier when
/// [`hdr::shrink`] finds nothing smaller or HDR shrinking is off. The metadata the policy
/// removes is blanked where it is ([`metadata::blank_metadata`]): the location, and with other
/// metadata off, as by default, the other metadata but XMP, which can hold the gain map's own.
/// Then the report says the output changed, at the same size, and whether the image is still HDR
/// ([`UnchangedReason::HdrFlattened`]).
fn hdr_jpeg(input: Vec<u8>, policy: MetadataPolicy) -> OptimizeResult {
    let input_size = input.len() as u64;
    let (bytes, changed, reason) = match metadata::blank_metadata(&input, policy) {
        Some(blanked) if blanked.flattened => (blanked.bytes, true, UnchangedReason::HdrFlattened),
        Some(blanked) => (blanked.bytes, true, UnchangedReason::Hdr),
        None => (input, false, UnchangedReason::Hdr),
    };
    result(
        input_size,
        bytes,
        ImageFormat::Jpeg,
        100.0,
        changed,
        Some(reason),
        &Search::default(),
    )
}

/// The first tier of a clipboard optimization (#28): a fast, lossless result, whatever the
/// quality preset, with no SSIMULACRA2 search; [`optimize`] is the second tier. A PNG gets one
/// fast oxipng compression. A JPEG has no fast lossless step, so it only loses the metadata
/// `metadata` removes. The first result is what is pasted first, so it follows the metadata
/// policy as [`optimize`] does. Never returns anything larger than the input. `pure_rust_png`
/// is [`OptimizeOptions::pure_rust_png`], with no default in the bindings. A GIF (#131) has no
/// fast step: it stays as it is, already optimal, until the second tier.
#[uniffi::export]
pub fn optimize_fast(
    input: Vec<u8>,
    metadata: MetadataPolicy,
    pure_rust_png: bool,
) -> Result<OptimizeResult, EngineError> {
    if gif_search::is_gif(&input) {
        let no_budget = Deadline::new(None);
        return Ok(smallest(
            input,
            None,
            ImageFormat::Gif,
            Search::default(),
            &no_budget,
        ));
    }
    let format = input_format(&input)?;
    if format == ImageFormat::Jpeg && metadata::is_hdr(format, &input) {
        return Ok(hdr_jpeg(input, metadata));
    }
    let stripped = metadata::strip(format, &input, metadata)?;
    let search = match format {
        ImageFormat::Png => png_search::fast(stripped.as_deref().unwrap_or(&input), pure_rust_png)?,
        _ => Search::default(),
    };
    // No budget: the fast tier is never cut short.
    Ok(smallest(
        input,
        stripped,
        format,
        search,
        &Deadline::new(None),
    ))
}

/// The smallest candidate that is smaller than the input without its removed metadata
/// (`stripped`); else that stripped input; else the input and why it stays.
fn smallest(
    input: Vec<u8>,
    stripped: Option<Vec<u8>>,
    format: ImageFormat,
    mut search: Search,
    deadline: &Deadline,
) -> OptimizeResult {
    let input_size = input.len() as u64;
    // The stripped input is never larger than the input. It can be the same size, when the GPS
    // data is blanked where it is, and is still a result: the location is gone.
    let best = std::mem::take(&mut search.candidates)
        .into_iter()
        .filter(|c| c.bytes.len() < input.len())
        .chain(stripped.map(|bytes| Candidate {
            bytes,
            score: 100.0,
        }))
        // A cancelled search's result is no longer wanted.
        .filter(|_| !deadline.cancelled())
        .min_by_key(|c| c.bytes.len());
    match best {
        Some(best) => result(
            input_size, best.bytes, format, best.score, true, None, &search,
        ),
        None => {
            let reason = if search.encode_failed {
                UnchangedReason::EncodeFailed
            } else if deadline.cut_short() || deadline.cancelled() {
                UnchangedReason::OutOfTime
            } else {
                UnchangedReason::AlreadyOptimal
            };
            result(
                input_size,
                input,
                format,
                100.0,
                false,
                Some(reason),
                &search,
            )
        }
    }
}

/// The input unchanged, out of time: what a cancelled search returns, as its caller no longer
/// wants what it found.
fn cancelled(input: Vec<u8>, format: ImageFormat) -> OptimizeResult {
    let input_size = input.len() as u64;
    let reason = Some(UnchangedReason::OutOfTime);
    result(
        input_size,
        input,
        format,
        100.0,
        false,
        reason,
        &Search::default(),
    )
}

/// An optimization's output and its report.
fn result(
    input_size: u64,
    bytes: Vec<u8>,
    format: ImageFormat,
    score: f64,
    changed: bool,
    unchanged_reason: Option<UnchangedReason>,
    search: &Search,
) -> OptimizeResult {
    OptimizeResult {
        report: OptimizeReport {
            input_size,
            output_size: bytes.len() as u64,
            format,
            score,
            changed,
            unchanged_reason,
            content: search.content,
        },
        bytes,
        transparent: search.transparent,
    }
}

/// Whether any RGBA8 pixel is not fully opaque.
pub(crate) fn has_transparency(rgba: &[u8]) -> bool {
    rgba.as_chunks::<4>().0.iter().any(|p| p[3] != 255)
}
