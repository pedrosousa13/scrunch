//! WebP with libwebp (ADR-0001): lossless for graphics, a lossy quality search for photos (#6).
//! libwebp only encodes; the engine's own output is decoded with the pure-Rust image-webp to
//! score it.

use std::ffi::c_int;
use std::ops::RangeInclusive;
use std::time::Duration;

use libwebp_sys as ffi;

use crate::budget::Deadline;
use crate::rgb_to_rgba;

/// libwebp's limit on the width and the height.
pub(crate) const MAX_DIMENSION: u32 = 16_383;

/// The libwebp quality settings the lossy search covers, as for JPEG.
pub(crate) const LOSSY_QUALITIES: RangeInclusive<u8> = 30..=95;

/// libwebp's lossy method (0, fastest, to 6). The default, 4, takes twice as long as 2 for files
/// 1% to 5% smaller: about 0.7 s against 0.35 s per encode of a 12 MP photo on an M3 Pro, too
/// slow for several trials in the app's 1 s budget.
const LOSSY_METHOD: c_int = 2;

/// libwebp's lossless effort level when there is time for it (`cwebp -z 6`, its default).
const LOSSLESS_LEVEL: u8 = 6;
/// The fastest lossless level, which goes first under a time budget: about 0.1 s on a
/// 2880 × 1800 screenshot on an M3 Pro, where level 6 can take over 1 s.
const FAST_LOSSLESS_LEVEL: u8 = 0;

/// Lossless WebP. With no time budget, at [`LOSSLESS_LEVEL`]. Under a budget, at the fastest
/// level first, then at [`LOSSLESS_LEVEL`], which libwebp stops when the budget runs out; the
/// smaller output wins.
pub(crate) fn lossless(
    rgba: &[u8],
    width: u32,
    height: u32,
    deadline: &Deadline,
) -> Option<Vec<u8>> {
    let level = |level| Mode::Lossless { level };
    if deadline.remaining().is_none() {
        return encode(rgba, width, height, level(LOSSLESS_LEVEL), None);
    }
    let fast = encode(rgba, width, height, level(FAST_LOSSLESS_LEVEL), None)?;
    match encode(rgba, width, height, level(LOSSLESS_LEVEL), Some(deadline)) {
        Some(better) if better.len() < fast.len() => Some(better),
        _ => Some(fast),
    }
}

/// How to encode.
#[derive(Debug, Clone, Copy)]
pub(crate) enum Mode {
    /// Lossless at libwebp's effort level (0 to 9, like `cwebp -z`). Pixel-identical, including
    /// the colors of fully transparent pixels.
    Lossless { level: u8 },
    /// Lossy at a libwebp quality from 0 to 100.
    Lossy { quality: u8 },
}

/// Encodes RGBA8 pixels, rows with no padding. A `deadline` stops the encode partway through.
/// None when the encode fails or is stopped.
pub(crate) fn encode(
    rgba: &[u8],
    width: u32,
    height: u32,
    mode: Mode,
    deadline: Option<&Deadline>,
) -> Option<Vec<u8>> {
    let (Ok(w), Ok(h)) = (c_int::try_from(width), c_int::try_from(height)) else {
        return None;
    };
    if rgba.len() != width as usize * height as usize * 4 {
        return None;
    }
    let stride = w.checked_mul(4)?;
    // SAFETY: every libwebp struct is initialized by its init function before use. The picture
    // borrows nothing: ImportRGBA copies the pixels. The writer and the deadline outlive
    // WebPEncode, the only call that uses the pointers to them, and both are freed below.
    unsafe {
        let mut config = std::mem::zeroed::<ffi::WebPConfig>();
        let preset = ffi::WebPPreset::WEBP_PRESET_DEFAULT;
        let version = ffi::WEBP_ENCODER_ABI_VERSION as c_int;
        if ffi::WebPConfigInitInternal(&mut config, preset, 75.0, version) == 0 {
            return None;
        }
        match mode {
            Mode::Lossless { level } => {
                if ffi::WebPConfigLosslessPreset(&mut config, c_int::from(level)) == 0 {
                    return None;
                }
                config.exact = 1;
            }
            Mode::Lossy { quality } => {
                config.quality = f32::from(quality);
                config.method = LOSSY_METHOD;
            }
        }
        config.thread_level = 1;
        if ffi::WebPValidateConfig(&config) == 0 {
            return None;
        }

        let mut picture = std::mem::zeroed::<ffi::WebPPicture>();
        if ffi::WebPPictureInitInternal(&mut picture, version) == 0 {
            return None;
        }
        picture.use_argb = c_int::from(matches!(mode, Mode::Lossless { .. }));
        picture.width = w;
        picture.height = h;
        let mut writer = std::mem::zeroed::<ffi::WebPMemoryWriter>();
        ffi::WebPMemoryWriterInit(&mut writer);
        picture.writer = Some(ffi::WebPMemoryWrite);
        picture.custom_ptr = (&raw mut writer).cast();
        if let Some(deadline) = deadline {
            picture.user_data = std::ptr::from_ref(deadline).cast_mut().cast();
            picture.progress_hook = Some(progress);
        }

        let encoded = ffi::WebPPictureImportRGBA(&mut picture, rgba.as_ptr(), stride) != 0
            && ffi::WebPEncode(&config, &mut picture) != 0;
        let result = encoded.then(|| std::slice::from_raw_parts(writer.mem, writer.size).to_vec());
        ffi::WebPMemoryWriterClear(&mut writer);
        ffi::WebPPictureFree(&mut picture);
        result
    }
}

/// libwebp's progress hook: 0 stops the encode.
unsafe extern "C" fn progress(_percent: c_int, picture: *const ffi::WebPPicture) -> c_int {
    // SAFETY: `encode` sets user_data to a deadline that outlives the encode.
    let deadline = unsafe { &*(*picture).user_data.cast::<Deadline>() };
    c_int::from(deadline.allows(Duration::ZERO))
}

/// Decodes a WebP the engine wrote, to RGBA8. None when it does not decode.
pub(crate) fn decode(bytes: &[u8]) -> Option<Vec<u8>> {
    let mut decoder = image_webp::WebPDecoder::new(std::io::Cursor::new(bytes)).ok()?;
    let mut buf = vec![0; decoder.output_buffer_size()?];
    decoder.read_image(&mut buf).ok()?;
    Some(if decoder.has_alpha() {
        buf
    } else {
        rgb_to_rgba(&buf)
    })
}

/// Adds an ICC profile and an EXIF block to a WebP that libwebp wrote, so the colors show as in
/// the input and the metadata the policy keeps stays: an ICCP chunk after the VP8X header, which
/// is added when the file has none (libwebp writes the simple format when there is no alpha to
/// carry), and an EXIF chunk after the image data. `alpha` sets the VP8X alpha flag for a
/// lossless file with transparency. None when the file is not what libwebp writes.
pub(crate) fn with_metadata(
    webp: &[u8],
    icc: Option<&[u8]>,
    exif: Option<&[u8]>,
    width: u32,
    height: u32,
    alpha: bool,
) -> Option<Vec<u8>> {
    const ICC_FLAG: u8 = 0x20;
    const ALPHA_FLAG: u8 = 0x10;
    const EXIF_FLAG: u8 = 0x08;
    let flags =
        if icc.is_some() { ICC_FLAG } else { 0 } | if exif.is_some() { EXIF_FLAG } else { 0 };
    if webp.get(..4)? != b"RIFF" || webp.get(8..12)? != b"WEBP" {
        return None;
    }
    let chunks = &webp[12..];
    let first = chunks.get(..4)?;
    let mut vp8x = Vec::with_capacity(18);
    let rest = if first == b"VP8X" {
        let header = chunks.get(..18)?;
        vp8x.extend_from_slice(header);
        vp8x[8] |= flags;
        &chunks[18..]
    } else {
        let (w, h) = (width.checked_sub(1)?, height.checked_sub(1)?);
        vp8x.extend_from_slice(b"VP8X");
        vp8x.extend_from_slice(&10u32.to_le_bytes());
        vp8x.push(flags | if alpha { ALPHA_FLAG } else { 0 });
        vp8x.extend_from_slice(&[0, 0, 0]);
        vp8x.extend_from_slice(&w.to_le_bytes()[..3]);
        vp8x.extend_from_slice(&h.to_le_bytes()[..3]);
        chunks
    };
    let extra = icc.map_or(0, <[u8]>::len) + exif.map_or(0, <[u8]>::len);
    let mut out = Vec::with_capacity(webp.len() + extra + 40);
    out.extend_from_slice(b"RIFF\0\0\0\0WEBP");
    out.extend_from_slice(&vp8x);
    let chunk = |out: &mut Vec<u8>, name: &[u8], data: &[u8]| -> Option<()> {
        out.extend_from_slice(name);
        out.extend_from_slice(&u32::try_from(data.len()).ok()?.to_le_bytes());
        out.extend_from_slice(data);
        // Chunks are padded to an even size.
        if data.len() % 2 == 1 {
            out.push(0);
        }
        Some(())
    };
    if let Some(icc) = icc {
        chunk(&mut out, b"ICCP", icc)?;
    }
    out.extend_from_slice(rest);
    if let Some(exif) = exif {
        chunk(&mut out, b"EXIF", exif)?;
    }
    let riff_size = u32::try_from(out.len() - 8).ok()?;
    out[4..8].copy_from_slice(&riff_size.to_le_bytes());
    Some(out)
}
