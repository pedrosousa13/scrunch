//! Scrunch engine: decodes and optimizes image bytes. It never touches files, the clipboard or
//! the network. Every input is untrusted: the app calls the engine only from its sandboxed
//! decoder helper, and the engine rejects oversized images before it allocates their pixels.

uniffi::setup_scaffolding!();

/// The widest or tallest image the engine accepts.
pub const MAX_DIMENSION: u32 = 65_535;
/// The most pixels the engine accepts: 100 megapixels, 400 MB as RGBA8. This caps the helper's
/// memory, because macOS gives XPC services no reliable hard memory limit.
pub const MAX_PIXELS: u64 = 100_000_000;

/// Options for [`optimize`].
#[derive(Debug, Clone, uniffi::Record)]
pub struct OptimizeOptions {
    /// oxipng preset, 0 (fastest) to 6 (smallest).
    pub level: u8,
    /// Time budget in milliseconds. Past it, oxipng tries no further optimizations and returns
    /// the best result so far. None means no budget.
    #[uniffi(default = None)]
    pub timeout_ms: Option<u64>,
}

impl Default for OptimizeOptions {
    fn default() -> Self {
        Self {
            level: 2,
            timeout_ms: None,
        }
    }
}

/// What [`optimize`] did.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct OptimizeReport {
    pub input_size: u64,
    pub output_size: u64,
    /// False when the output is the input, byte for byte.
    pub changed: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct OptimizeResult {
    pub bytes: Vec<u8>,
    pub report: OptimizeReport,
}

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum EngineError {
    #[error("input is not a valid PNG: {reason}")]
    InvalidPng { reason: String },
    #[error("input is not an image format the engine decodes")]
    UnsupportedFormat,
    #[error("image is {width}x{height}, larger than the engine accepts")]
    ImageTooLarge { width: u32, height: u32 },
}

/// Decoded pixels: 8-bit RGBA, unpremultiplied, rows top to bottom with no padding.
#[derive(Debug, Clone, uniffi::Record)]
pub struct DecodedImage {
    pub width: u32,
    pub height: u32,
    pub rgba: Vec<u8>,
}

const PNG_SIGNATURE: &[u8] = b"\x89PNG\r\n\x1a\n";

/// Decodes the first frame of an image to RGBA8. Only PNG for now; the format is detected from
/// the bytes, so more decoders can be added here.
#[uniffi::export]
pub fn decode(input: Vec<u8>) -> Result<DecodedImage, EngineError> {
    if input.starts_with(PNG_SIGNATURE) {
        decode_png(&input)
    } else {
        Err(EngineError::UnsupportedFormat)
    }
}

fn check_size(width: u32, height: u32) -> Result<(), EngineError> {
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

/// Decodes the whole PNG with the pure-Rust decoder, one row at a time, through IEND.
/// oxipng inflates with C code (libdeflate), so it only ever sees bytes that pass this.
fn validate_png(input: &[u8]) -> Result<(), EngineError> {
    let mut reader = png_reader(input, png::Transformations::IDENTITY)?;
    while reader.next_row().map_err(invalid_png)?.is_some() {}
    reader.finish().map_err(invalid_png)
}

fn decode_png(input: &[u8]) -> Result<DecodedImage, EngineError> {
    let mut reader = png_reader(
        input,
        png::Transformations::normalize_to_color8() | png::Transformations::ALPHA,
    )?;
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
    Ok(DecodedImage {
        width: frame.width,
        height: frame.height,
        rgba,
    })
}

/// Optimizes a PNG losslessly. Returns the input unchanged when the result would not be smaller.
#[uniffi::export]
pub fn optimize(input: Vec<u8>, options: OptimizeOptions) -> Result<OptimizeResult, EngineError> {
    validate_png(&input)?;
    let mut opts = oxipng::Options::from_preset(options.level);
    opts.timeout = options.timeout_ms.map(std::time::Duration::from_millis);
    let output =
        oxipng::optimize_from_memory(&input, &opts).map_err(|e| EngineError::InvalidPng {
            reason: e.to_string(),
        })?;
    let input_size = input.len() as u64;
    let bytes = if output.len() < input.len() {
        output
    } else {
        input
    };
    let output_size = bytes.len() as u64;
    Ok(OptimizeResult {
        bytes,
        report: OptimizeReport {
            input_size,
            output_size,
            changed: output_size < input_size,
        },
    })
}
