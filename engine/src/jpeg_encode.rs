//! JPEG encoding through the C shims in csrc/: jpegli first, mozjpeg when jpegli fails; or, with
//! the "Pure-Rust JPEG encoder" setting, zenjpeg (#186). And the lossless rewrite of a JPEG's
//! coefficients with mozjpeg; or, with the setting, zenjpeg (#200).
//!
//! The shims catch the encoders' errors with setjmp/longjmp in C and return an error code, so
//! nothing unwinds through C or C++ frames.

use std::ffi::c_int;

use crate::budget::Deadline;

mod ffi {
    use std::ffi::c_int;

    #[repr(C)]
    pub struct Marker {
        pub marker: u8,
        pub data: *const u8,
        pub len: usize,
    }

    #[repr(C)]
    pub struct Params {
        pub pixels: *const u8,
        pub width: u32,
        pub height: u32,
        pub gray: c_int,
        pub quality: c_int,
        pub fast: c_int,
        pub markers: *const Marker,
        pub marker_count: usize,
    }

    unsafe extern "C" {
        pub fn scrunch_jpegli_encode(
            params: *const Params,
            out: *mut *mut u8,
            out_len: *mut usize,
        ) -> c_int;
        pub fn scrunch_mozjpeg_encode(
            params: *const Params,
            out: *mut *mut u8,
            out_len: *mut usize,
        ) -> c_int;
        pub fn scrunch_mozjpeg_transcode(
            input: *const u8,
            input_len: usize,
            markers: *const Marker,
            marker_count: usize,
            out: *mut *mut u8,
            out_len: *mut usize,
        ) -> c_int;
        pub fn scrunch_jpeg_free(buffer: *mut u8);
    }
}

// Links mozjpeg's libjpeg, which only the C shim calls.
use mozjpeg_sys as _;

/// What to encode. `pixels` is RGB8, or one byte per pixel when `gray` is set.
pub(crate) struct Image<'a> {
    pub pixels: &'a [u8],
    pub width: u32,
    pub height: u32,
    pub gray: bool,
}

/// The encoder failed (jpegli and mozjpeg both, or zenjpeg), or a cancel stopped zenjpeg.
#[derive(Debug)]
pub(crate) struct EncodeFailed;

/// Which encoder [`encode`] uses: [`crate::OptimizeOptions::pure_rust_jpeg`] (#186).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum JpegEncoder {
    /// jpegli, and mozjpeg when jpegli fails.
    Jpegli,
    /// zenjpeg, pure Rust. No fallback: a cancel must not start another encode.
    Zenjpeg,
}

impl JpegEncoder {
    pub(crate) fn new(pure_rust_jpeg: bool) -> Self {
        if pure_rust_jpeg {
            Self::Zenjpeg
        } else {
            Self::Jpegli
        }
    }
}

/// One library that [`encode_with`] calls; a [`JpegEncoder`] uses one or two of them. The test
/// hooks count encodes and inject failures per library.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum EncoderLibrary {
    Jpegli,
    Mozjpeg,
    Zenjpeg,
}

/// How an encoder writes the image.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum EncodeSpeed {
    /// Progressive scans and optimized Huffman tables: the smallest file.
    Full,
    /// Each encoder's fastest settings: sequential (baseline) scans and the standard Huffman
    /// tables, one pass over the image. For an image too large for the full encode to end in
    /// time (#10); the file is larger.
    Fast,
}

/// Encodes with `encoder` at [`EncodeSpeed::Full`]: `quality` on the libjpeg 1–100 scale, and
/// `markers` (APPn or COM segments) copied into the output in their order. [`JpegEncoder::new`]
/// maps the setting to `encoder` (#186), and [`encode_at`] maps `encoder` to the libraries it
/// calls. A cancel of `deadline` stops a zenjpeg encode at its next row; jpegli and mozjpeg run
/// to their end. A budget that runs out stops neither: the quality search stops between trials.
pub(crate) fn encode(
    image: &Image<'_>,
    quality: u8,
    markers: &[(u8, Vec<u8>)],
    encoder: JpegEncoder,
    deadline: &Deadline,
) -> Result<Vec<u8>, EncodeFailed> {
    encode_at(
        image,
        quality,
        markers,
        EncodeSpeed::Full,
        encoder,
        deadline,
    )
}

/// Like [`encode`], at `speed`.
pub(crate) fn encode_at(
    image: &Image<'_>,
    quality: u8,
    markers: &[(u8, Vec<u8>)],
    speed: EncodeSpeed,
    encoder: JpegEncoder,
    deadline: &Deadline,
) -> Result<Vec<u8>, EncodeFailed> {
    let with = |encoder| encode_with(encoder, image, quality, markers, speed, deadline);
    match encoder {
        JpegEncoder::Jpegli => {
            with(EncoderLibrary::Jpegli).or_else(|_| with(EncoderLibrary::Mozjpeg))
        }
        JpegEncoder::Zenjpeg => with(EncoderLibrary::Zenjpeg),
    }
}

/// zenjpeg's chroma subsampling, chosen from measurements on the parity fixtures (#186): 4:2:0
/// is 1.1% smaller than jpegli at Balanced and 0.3% larger at Smallest, and one encode takes at
/// most 1.28 times jpegli's; 4:4:4 is 4.0% and 10.3% larger and takes up to 1.73 times as long.
/// Searching both and keeping the smaller would save 0.6% at Balanced, nothing at Smallest, for
/// twice the trials (docs/benchmarks/2026-12-05-pure-rust-jpeg.md).
const ZENJPEG_SUBSAMPLING: zenjpeg::encoder::ChromaSubsampling =
    zenjpeg::encoder::ChromaSubsampling::Quarter;

/// Stops a zenjpeg encode or lossless rewrite once the search is cancelled, but not when the
/// budget runs out.
struct UntilCancelled<'a>(&'a Deadline);

impl enough::Stop for UntilCancelled<'_> {
    fn check(&self) -> Result<(), enough::StopReason> {
        #[cfg(test)]
        hooks::count_check();
        if self.0.cancelled() {
            Err(enough::StopReason::Cancelled)
        } else {
            Ok(())
        }
    }
}

/// libjpeg's largest width or height (JPEG_MAX_DIMENSION), which jpegli and mozjpeg enforce.
const MAX_DIMENSION: u32 = 65_500;
/// The most data a segment can hold: its 16-bit length counts itself.
const SEGMENT_MAX: usize = 65_533;

/// zenjpeg 0.8.4 returns an output for a width of 70,000 and for a segment over [`SEGMENT_MAX`],
/// though neither fits its 16-bit field. Both are refused here first, at libjpeg's limits, so
/// zenjpeg fails where jpegli and mozjpeg fail.
fn zenjpeg_encode(
    image: &Image<'_>,
    quality: u8,
    markers: &[(u8, Vec<u8>)],
    speed: EncodeSpeed,
    deadline: &Deadline,
) -> Result<Vec<u8>, EncodeFailed> {
    if image.width.max(image.height) > MAX_DIMENSION
        || markers.iter().any(|(_, data)| data.len() > SEGMENT_MAX)
    {
        return Err(EncodeFailed);
    }
    use zenjpeg::encoder::{EncoderConfig, HuffmanStrategy, PixelLayout};
    let (config, layout) = if image.gray {
        (EncoderConfig::grayscale(quality), PixelLayout::Gray8Srgb)
    } else {
        let config = EncoderConfig::ycbcr(quality, ZENJPEG_SUBSAMPLING);
        (config, PixelLayout::Rgb8Srgb)
    };
    // No restart markers, as jpegli writes none: they only add bytes here.
    let mut config = config.restart_mcu_rows(0);
    if speed == EncodeSpeed::Fast {
        config = config.progressive(false).huffman(HuffmanStrategy::Fixed);
    }
    let stop = UntilCancelled(deadline);
    let encoded = config
        .request()
        .stop(&stop)
        .encode_bytes(image.pixels, image.width, image.height, layout)
        .map_err(|_| EncodeFailed)?;
    with_segments(&encoded, markers)
}

/// `jpeg` with `markers` right after its SOI, in their order, where jpegli and mozjpeg write
/// them. zenjpeg is given none: it sorts the segments it is given by type and leaves out a
/// Multi-Picture Format index, which an HDR JPEG's primary image keeps in its place (#171).
fn with_segments(jpeg: &[u8], markers: &[(u8, Vec<u8>)]) -> Result<Vec<u8>, EncodeFailed> {
    let rest = jpeg.strip_prefix(&[0xFF, 0xD8]).ok_or(EncodeFailed)?;
    let size: usize = markers.iter().map(|(_, data)| 4 + data.len()).sum();
    let mut out = Vec::with_capacity(jpeg.len() + size);
    out.extend_from_slice(&[0xFF, 0xD8]);
    for (marker, data) in markers {
        // Fits: zenjpeg_encode refused longer segments.
        let length = u16::try_from(data.len() + 2).map_err(|_| EncodeFailed)?;
        out.extend_from_slice(&[0xFF, *marker]);
        out.extend_from_slice(&length.to_be_bytes());
        out.extend_from_slice(data);
    }
    out.extend_from_slice(rest);
    Ok(out)
}

fn encode_with(
    library: EncoderLibrary,
    image: &Image<'_>,
    quality: u8,
    markers: &[(u8, Vec<u8>)],
    speed: EncodeSpeed,
    deadline: &Deadline,
) -> Result<Vec<u8>, EncodeFailed> {
    #[cfg(test)]
    if hooks::fails(library) {
        return Err(EncodeFailed);
    }
    let channels = if image.gray { 1 } else { 3 };
    if image.pixels.len() != image.width as usize * image.height as usize * channels {
        return Err(EncodeFailed);
    }
    let bytes = match library {
        EncoderLibrary::Jpegli => {
            shim_encode(ffi::scrunch_jpegli_encode, image, quality, markers, speed)?
        }
        EncoderLibrary::Mozjpeg => {
            shim_encode(ffi::scrunch_mozjpeg_encode, image, quality, markers, speed)?
        }
        EncoderLibrary::Zenjpeg => zenjpeg_encode(image, quality, markers, speed, deadline)?,
    };
    #[cfg(test)]
    hooks::record(library);
    Ok(bytes)
}

/// The signature of the C shims' encode functions.
type ShimEncode = unsafe extern "C" fn(*const ffi::Params, *mut *mut u8, *mut usize) -> c_int;

/// Encodes through `shim`, jpegli's or mozjpeg's. `image`'s pixel count is already checked.
fn shim_encode(
    shim: ShimEncode,
    image: &Image<'_>,
    quality: u8,
    markers: &[(u8, Vec<u8>)],
    speed: EncodeSpeed,
) -> Result<Vec<u8>, EncodeFailed> {
    let markers = ffi_markers(markers);
    let params = ffi::Params {
        pixels: image.pixels.as_ptr(),
        width: image.width,
        height: image.height,
        gray: c_int::from(image.gray),
        quality: c_int::from(quality),
        fast: c_int::from(speed == EncodeSpeed::Fast),
        markers: markers.as_ptr(),
        marker_count: markers.len(),
    };
    let (mut out, mut len) = (std::ptr::null_mut(), 0usize);
    // SAFETY: params points at live buffers whose lengths match its fields (checked by
    // encode_with); the shim writes only to out and len, and on success hands over a malloc'd
    // buffer.
    let status = unsafe { shim(&params, &mut out, &mut len) };
    take_output(status, out, len)
}

/// Rewrites a JPEG without decoding its pixels: the same DCT coefficients, as progressive scans
/// with optimized Huffman tables (jpegtran-style), and `markers` (APPn or COM segments) copied
/// into the output. mozjpeg rewrites it, or zenjpeg with the "Pure-Rust JPEG encoder" setting
/// (#200). A cancel of `deadline` stops a zenjpeg rewrite between its steps; mozjpeg runs to
/// its end.
pub(crate) fn transcode(
    input: &[u8],
    markers: &[(u8, Vec<u8>)],
    encoder: JpegEncoder,
    deadline: &Deadline,
) -> Result<Vec<u8>, EncodeFailed> {
    #[cfg(test)]
    if hooks::transcode_fails() {
        return Err(EncodeFailed);
    }
    match encoder {
        JpegEncoder::Jpegli => mozjpeg_transcode(input, markers),
        JpegEncoder::Zenjpeg => match zenjpeg_transcode(input, markers, deadline)? {
            Some(output) => Ok(output),
            None => mozjpeg_transcode(input, markers),
        },
    }
}

/// zenjpeg's lossless restructure, as progressive scans; None when it would not write the input
/// as the standard says ([`scans_cover_only_the_image`]). restructure reads the input with
/// libjpeg's tolerance: a truncated scan is filled with zeros, which is not the same image. A
/// strict read of the coefficients first refuses such input, as the mozjpeg shim does on a
/// warning.
fn zenjpeg_transcode(
    input: &[u8],
    markers: &[(u8, Vec<u8>)],
    deadline: &Deadline,
) -> Result<Option<Vec<u8>>, EncodeFailed> {
    use zenjpeg::decoder::{Decoder, PreserveConfig, Strictness};
    use zenjpeg::lossless::{OutputMode, RestructureConfig, restructure};
    if markers.iter().any(|(_, data)| data.len() > SEGMENT_MAX) {
        return Err(EncodeFailed);
    }
    let stop = UntilCancelled(deadline);
    let coefficients = Decoder::new()
        .strictness(Strictness::Strict)
        .preserve(PreserveConfig::none())
        .decode_coefficients(input, &stop)
        .map_err(|_| EncodeFailed)?;
    if !scans_cover_only_the_image(&coefficients) {
        return Ok(None);
    }
    let config = RestructureConfig {
        output_mode: OutputMode::Progressive,
        ..RestructureConfig::default()
    };
    let output = restructure(input, &config, &stop).map_err(|_| EncodeFailed)?;
    let ids: Vec<u8> = coefficients.components.iter().map(|c| c.id).collect();
    with_own_segments(&output, &ids, markers)
}

/// `jpeg`, from restructure, with the APPn and COM segments it copied from the input right after
/// its SOI replaced: by the JFIF or Adobe segment that mozjpeg writes ([`libjpeg_header`]), then
/// `markers`. `ids` are the input's component ids. None when libjpeg would warn about the
/// input's Adobe transform, so mozjpeg would refuse it.
fn with_own_segments(
    jpeg: &[u8],
    ids: &[u8],
    markers: &[(u8, Vec<u8>)],
) -> Result<Option<Vec<u8>>, EncodeFailed> {
    let mut copied = Vec::new();
    let mut at = 2;
    while let Some(&[0xFF, marker, high, low]) = jpeg.get(at..at + 4) {
        if !matches!(marker, 0xE0..=0xEF | 0xFE) {
            break;
        }
        let end = at + 2 + usize::from(u16::from_be_bytes([high, low]));
        copied.push((marker, jpeg.get(at + 4..end).ok_or(EncodeFailed)?));
        at = end;
    }
    let rest = jpeg.get(at..).ok_or(EncodeFailed)?;
    let Some(header) = libjpeg_header(&copied, ids) else {
        return Ok(None);
    };
    let segments: Vec<_> = header.into_iter().chain(markers.iter().cloned()).collect();
    with_segments(&[[0xFF, 0xD8].as_slice(), rest].concat(), &segments).map(Some)
}

/// The JFIF segment's marker.
const APP0: u8 = 0xE0;
/// The Adobe segment's marker.
const APP14: u8 = 0xEE;

/// The JFIF (APP0) or Adobe (APP14) segment that mozjpeg's rewrite writes for an input with
/// these `segments` and component `ids`: the color space as libjpeg's `jpeg_read_header` reads
/// it, from the input's JFIF and Adobe segments and its ids, and the JFIF version and density as
/// `jpeg_copy_critical_parameters` copies them. JFIF for gray and YCbCr; Adobe for RGB and CMYK
/// (transform 0) and YCCK (transform 2); none for another number of components. None when the
/// Adobe transform is not one libjpeg knows for the number of components (3 without JFIF: 0 or
/// 1; 4: 0 or 2): libjpeg warns, and mozjpeg refuses the rewrite.
fn libjpeg_header(segments: &[(u8, &[u8])], ids: &[u8]) -> Option<Option<(u8, Vec<u8>)>> {
    let jfif = segments
        .iter()
        .find(|(marker, data)| *marker == APP0 && data.len() >= 14 && data.starts_with(b"JFIF\0"))
        .map(|(_, data)| *data);
    let transform = segments
        .iter()
        .find(|(marker, data)| *marker == APP14 && data.len() >= 12 && data.starts_with(b"Adobe"))
        .map(|(_, data)| data[11]);
    let adobe = match (ids.len(), jfif, transform) {
        (1, ..) | (3, Some(_), _) | (3, None, Some(1)) => None,
        (3, None, Some(0)) => Some(0),
        (3, None, None) => (ids == b"RGB").then_some(0),
        (4, _, Some(0) | None) => Some(0),
        (4, _, Some(2)) => Some(2),
        (3 | 4, _, Some(_)) => return None,
        _ => return Some(None),
    };
    if let Some(transform) = adobe {
        let mut data = b"Adobe\0\x64\0\0\0\0".to_vec();
        data.push(transform);
        return Some(Some((APP14, data)));
    }
    let mut data = b"JFIF\0".to_vec();
    match jfif {
        Some(input) => {
            let version = if matches!(input[5], 1 | 2) {
                &input[5..7]
            } else {
                &[1, 1]
            };
            data.extend_from_slice(version);
            data.extend_from_slice(&input[7..12]);
        }
        None => data.extend_from_slice(&[1, 1, 0, 0, 1, 0, 1]),
    }
    data.extend_from_slice(&[0, 0]);
    Some(Some((APP0, data)))
}

/// Whether each component stores only the blocks that its size covers. zenjpeg 0.8.4 writes every
/// block it stores into a progressive scan of one component, the blocks that pad the last MCU
/// row or column included, where a decoder reads only those its size covers (T.81, A.2.2).
/// `photo-caption.jpg`, 900 pixels high in 4:2:0, has a row of padding blocks: libjpeg decodes
/// the output, but zune-jpeg, the engine's decoder, refuses it (#200).
fn scans_cover_only_the_image(coefficients: &zenjpeg::decoder::DecodedCoefficients) -> bool {
    let components = &coefficients.components;
    let h_max = components.iter().map(|c| c.h_samp).max().unwrap_or(1);
    let v_max = components.iter().map(|c| c.v_samp).max().unwrap_or(1);
    let blocks = |size: u32, samp: u8, max: u8| {
        (size as usize * usize::from(samp))
            .div_ceil(usize::from(max).max(1))
            .div_ceil(8)
    };
    components.iter().all(|c| {
        c.blocks_wide == blocks(coefficients.width, c.h_samp, h_max)
            && c.blocks_high == blocks(coefficients.height, c.v_samp, v_max)
    })
}

/// The rewrite through the mozjpeg shim.
fn mozjpeg_transcode(input: &[u8], markers: &[(u8, Vec<u8>)]) -> Result<Vec<u8>, EncodeFailed> {
    let markers = ffi_markers(markers);
    let (mut out, mut len) = (std::ptr::null_mut(), 0usize);
    // SAFETY: input and markers point at live buffers of the lengths passed; the shim reads
    // them, writes only to out and len, and on success hands over a malloc'd buffer.
    let status = unsafe {
        ffi::scrunch_mozjpeg_transcode(
            input.as_ptr(),
            input.len(),
            markers.as_ptr(),
            markers.len(),
            &mut out,
            &mut len,
        )
    };
    take_output(status, out, len)
}

/// The segments in the shims' form. The result borrows from `markers`' data.
fn ffi_markers(markers: &[(u8, Vec<u8>)]) -> Vec<ffi::Marker> {
    markers
        .iter()
        .map(|(marker, data)| ffi::Marker {
            marker: *marker,
            data: data.as_ptr(),
            len: data.len(),
        })
        .collect()
}

/// Copies a shim's output into a Vec and frees it.
fn take_output(status: c_int, out: *mut u8, len: usize) -> Result<Vec<u8>, EncodeFailed> {
    if status != 0 || out.is_null() {
        return Err(EncodeFailed);
    }
    // SAFETY: on success out points at len initialized bytes we own until we free them.
    let bytes = unsafe { std::slice::from_raw_parts(out, len) }.to_vec();
    // SAFETY: out came from the shim and is freed once.
    unsafe { ffi::scrunch_jpeg_free(out) };
    Ok(bytes)
}

/// Test hooks: make an encoder or the lossless rewrite fail, and count successful encodes per
/// encoder.
#[cfg(test)]
pub(crate) mod hooks {
    use super::EncoderLibrary;
    use crate::Cancellation;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    use std::sync::{Arc, Mutex};

    static FAIL_JPEGLI: AtomicBool = AtomicBool::new(false);
    static FAIL_MOZJPEG: AtomicBool = AtomicBool::new(false);
    static FAIL_ZENJPEG: AtomicBool = AtomicBool::new(false);
    static FAIL_TRANSCODE: AtomicBool = AtomicBool::new(false);
    static JPEGLI_ENCODES: AtomicUsize = AtomicUsize::new(0);
    static MOZJPEG_ENCODES: AtomicUsize = AtomicUsize::new(0);
    static ZENJPEG_ENCODES: AtomicUsize = AtomicUsize::new(0);
    static CHECKS: AtomicUsize = AtomicUsize::new(0);
    /// The cancellation to cancel at the check that makes [`CHECKS`] this many.
    static CANCEL_AT: Mutex<Option<(usize, Arc<Cancellation>)>> = Mutex::new(None);
    /// Tests that touch the hooks hold this, so they do not see each other's settings.
    pub static LOCK: Mutex<()> = Mutex::new(());

    /// Sets which encoders fail, lets the lossless rewrite work, and zeroes the counts. Every
    /// hook test starts with this, so a test that panicked leaves nothing set for the next one.
    pub fn set_failing(jpegli: bool, mozjpeg: bool) {
        FAIL_JPEGLI.store(jpegli, Ordering::SeqCst);
        FAIL_MOZJPEG.store(mozjpeg, Ordering::SeqCst);
        FAIL_ZENJPEG.store(false, Ordering::SeqCst);
        FAIL_TRANSCODE.store(false, Ordering::SeqCst);
        JPEGLI_ENCODES.store(0, Ordering::SeqCst);
        MOZJPEG_ENCODES.store(0, Ordering::SeqCst);
        ZENJPEG_ENCODES.store(0, Ordering::SeqCst);
        CHECKS.store(0, Ordering::SeqCst);
        *CANCEL_AT.lock().unwrap_or_else(|e| e.into_inner()) = None;
    }

    /// The stop hook's checks since the last [`set_failing`].
    pub fn checks() -> usize {
        CHECKS.load(Ordering::SeqCst)
    }

    /// Cancels `cancellation` from inside the stop hook's `count`th check from now, so the
    /// check sees the cancel while the work is under way.
    pub fn cancel_at_check(count: usize, cancellation: Arc<Cancellation>) {
        let at = CHECKS.load(Ordering::SeqCst) + count;
        *CANCEL_AT.lock().unwrap_or_else(|e| e.into_inner()) = Some((at, cancellation));
    }

    pub(super) fn count_check() {
        let checks = CHECKS.fetch_add(1, Ordering::SeqCst) + 1;
        if let Some((at, cancellation)) = &*CANCEL_AT.lock().unwrap_or_else(|e| e.into_inner())
            && *at == checks
        {
            cancellation.cancel();
        }
    }

    /// Makes the lossless rewrite fail, until set back or reset by [`set_failing`].
    pub fn set_transcode_failing(failing: bool) {
        FAIL_TRANSCODE.store(failing, Ordering::SeqCst);
    }

    pub(super) fn transcode_fails() -> bool {
        FAIL_TRANSCODE.load(Ordering::SeqCst)
    }

    pub fn encodes(library: EncoderLibrary) -> usize {
        match library {
            EncoderLibrary::Jpegli => JPEGLI_ENCODES.load(Ordering::SeqCst),
            EncoderLibrary::Mozjpeg => MOZJPEG_ENCODES.load(Ordering::SeqCst),
            EncoderLibrary::Zenjpeg => ZENJPEG_ENCODES.load(Ordering::SeqCst),
        }
    }

    pub(super) fn fails(library: EncoderLibrary) -> bool {
        match library {
            EncoderLibrary::Jpegli => FAIL_JPEGLI.load(Ordering::SeqCst),
            EncoderLibrary::Mozjpeg => FAIL_MOZJPEG.load(Ordering::SeqCst),
            EncoderLibrary::Zenjpeg => FAIL_ZENJPEG.load(Ordering::SeqCst),
        }
    }

    pub(super) fn record(library: EncoderLibrary) {
        match library {
            EncoderLibrary::Jpegli => JPEGLI_ENCODES.fetch_add(1, Ordering::SeqCst),
            EncoderLibrary::Mozjpeg => MOZJPEG_ENCODES.fetch_add(1, Ordering::SeqCst),
            EncoderLibrary::Zenjpeg => ZENJPEG_ENCODES.fetch_add(1, Ordering::SeqCst),
        };
    }
}

#[cfg(test)]
mod tests {
    use super::{
        EncodeFailed, EncodeSpeed, EncoderLibrary, Image, JpegEncoder, encode, encode_with, hooks,
        transcode,
    };
    use crate::budget::Deadline;

    /// Keeps the hook tests from making these encoders fail meanwhile, and clears whatever a
    /// hook test that panicked left set.
    fn no_hooks() -> std::sync::MutexGuard<'static, ()> {
        let lock = hooks::LOCK.lock().unwrap_or_else(|e| e.into_inner());
        hooks::set_failing(false, false);
        lock
    }

    const ALL: [EncoderLibrary; 3] = [
        EncoderLibrary::Jpegli,
        EncoderLibrary::Mozjpeg,
        EncoderLibrary::Zenjpeg,
    ];

    fn gray(width: u32, height: u32) -> Vec<u8> {
        vec![128; width as usize * height as usize]
    }

    fn image(pixels: &[u8], width: u32, height: u32) -> Image<'_> {
        Image {
            pixels,
            width,
            height,
            gray: true,
        }
    }

    /// The encoders reject a width over 65,500: jpegli and mozjpeg in start_compress, through
    /// error_exit, the shim's longjmp path, before any output; zenjpeg before it encodes.
    #[test]
    fn a_width_over_the_jpeg_limit_returns_an_error_from_every_encoder() {
        let _hooks = no_hooks();
        let pixels = gray(70_000, 1);
        for encoder in ALL {
            let result = encode_with(
                encoder,
                &image(&pixels, 70_000, 1),
                80,
                &[],
                EncodeSpeed::Full,
                &Deadline::new(None),
            );
            assert!(matches!(result, Err(EncodeFailed)), "{encoder:?}");
        }
    }

    /// Two 60 KB segments grow the output buffer past its first 64 KB; a 70 KB one is over the
    /// 65,533-byte segment limit and fails after that growth. The shims' error path must free
    /// the grown buffer exactly once; zenjpeg must refuse the segment too.
    #[test]
    fn an_error_after_the_output_grew_returns_an_error_from_every_encoder() {
        let _hooks = no_hooks();
        let pixels = gray(16, 16);
        let markers = [
            (0xE1, vec![1; 60_000]),
            (0xE2, vec![2; 60_000]),
            (0xE3, vec![3; 70_000]),
        ];
        for encoder in ALL {
            let result = encode_with(
                encoder,
                &image(&pixels, 16, 16),
                80,
                &markers,
                EncodeSpeed::Full,
                &Deadline::new(None),
            );
            assert!(matches!(result, Err(EncodeFailed)), "{encoder:?}");
        }
    }

    #[test]
    fn output_that_outgrows_the_first_buffer_still_encodes() {
        let _hooks = no_hooks();
        let pixels = gray(16, 16);
        let markers = [(0xE1, vec![1; 60_000]), (0xE2, vec![2; 60_000])];
        for encoder in ALL {
            let bytes = encode_with(
                encoder,
                &image(&pixels, 16, 16),
                80,
                &markers,
                EncodeSpeed::Full,
                &Deadline::new(None),
            )
            .unwrap();
            assert!(bytes.len() > 120_000, "{encoder:?}");
            assert!(crate::jpeg::decode_jpeg(&bytes).is_ok(), "{encoder:?}");
        }
    }

    /// The first start-of-frame marker: 0xC0 sequential (baseline), 0xC2 progressive. None when
    /// the segments end, or run past the data, before one.
    fn frame_marker(jpeg: &[u8]) -> Option<u8> {
        let mut at = 2;
        loop {
            let [0xFF, marker, high, low] = *jpeg.get(at..at + 4)? else {
                return None;
            };
            if matches!(marker, 0xC0..=0xC2) {
                return Some(marker);
            }
            at += 2 + usize::from(u16::from_be_bytes([high, low]));
        }
    }

    /// The fast settings (#10) give a sequential JPEG, from every encoder; the full ones a
    /// progressive one.
    #[test]
    fn the_fast_settings_encode_sequential_scans_in_every_encoder() {
        let _hooks = no_hooks();
        let pixels: Vec<u8> = (0..64 * 64 * 3).map(|i| (i * 7 % 251) as u8).collect();
        let image = Image {
            pixels: &pixels,
            width: 64,
            height: 64,
            gray: false,
        };
        for encoder in ALL {
            let deadline = Deadline::new(None);
            let fast = encode_with(encoder, &image, 95, &[], EncodeSpeed::Fast, &deadline);
            let full = encode_with(encoder, &image, 95, &[], EncodeSpeed::Full, &deadline);
            let (fast, full) = (fast.unwrap(), full.unwrap());

            assert_eq!(frame_marker(&fast), Some(0xC0), "{encoder:?}");
            assert_eq!(frame_marker(&full), Some(0xC2), "{encoder:?}");
            let decoded = crate::jpeg::decode_jpeg(&fast).unwrap();
            assert_eq!((decoded.width, decoded.height), (64, 64), "{encoder:?}");
        }
    }

    fn photo() -> Vec<u8> {
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/photo-12mp.jpg");
        std::fs::read(path).unwrap()
    }

    #[test]
    fn a_transcoded_jpeg_is_smaller_and_decodes_to_the_same_pixels() {
        let _hooks = no_hooks();
        let input = photo();

        let output = transcode(&input, &[], JpegEncoder::Jpegli, &Deadline::new(None)).unwrap();

        assert!(
            output.len() < input.len(),
            "{} {}",
            output.len(),
            input.len()
        );
        let decode = |bytes: &[u8]| crate::jpeg::decode_jpeg(bytes).unwrap().rgb;
        assert!(decode(&output) == decode(&input));
    }

    #[test]
    fn transcoding_copies_the_given_markers() {
        let _hooks = no_hooks();
        let comment = b"scrunch transcode test".to_vec();

        let output = transcode(
            &photo(),
            &[(0xFE, comment.clone())],
            JpegEncoder::Jpegli,
            &Deadline::new(None),
        )
        .unwrap();

        let segments = crate::metadata::jpeg_metadata_segments(&output);
        assert_eq!(segments, vec![(0xFE, comment)]);
    }

    /// A file that libjpeg cannot read fails through error_exit, the shim's longjmp path.
    #[test]
    fn transcoding_a_file_that_is_not_a_jpeg_returns_an_error() {
        let _hooks = no_hooks();
        for encoder in [JpegEncoder::Jpegli, JpegEncoder::Zenjpeg] {
            let deadline = Deadline::new(None);
            let result = transcode(b"not a jpeg at all", &[], encoder, &deadline);
            assert!(matches!(result, Err(EncodeFailed)), "{encoder:?}");
        }
    }

    /// A truncated file makes libjpeg warn and fill the rest with gray, and zenjpeg fill it with
    /// zeros; that is not the same image, so it is an error, from either library.
    #[test]
    fn transcoding_a_truncated_jpeg_returns_an_error() {
        let _hooks = no_hooks();
        let input = photo();
        for encoder in [JpegEncoder::Jpegli, JpegEncoder::Zenjpeg] {
            let deadline = Deadline::new(None);
            let result = transcode(&input[..input.len() / 2], &[], encoder, &deadline);
            assert!(matches!(result, Err(EncodeFailed)), "{encoder:?}");
        }
    }

    /// A test that panics with the rewrite set to fail must not leak that into the next one:
    /// the reset every hook test runs clears it.
    #[test]
    fn resetting_the_hooks_also_lets_the_rewrite_work_again() {
        let _hooks = no_hooks();
        hooks::set_transcode_failing(true);

        hooks::set_failing(false, false);

        assert!(transcode(&photo(), &[], JpegEncoder::Jpegli, &Deadline::new(None)).is_ok());
    }

    fn fixture(name: &str) -> Vec<u8> {
        let path = format!("{}/tests/fixtures/{name}", env!("CARGO_MANIFEST_DIR"));
        std::fs::read(path).unwrap()
    }

    /// A gray JPEG from jpegli at quality 92: 512 × 512 of a pattern with fine detail.
    fn gray_jpeg() -> Vec<u8> {
        let pixels: Vec<u8> = (0..512u32 * 512)
            .map(|i| ((i % 512) * 3 + (i / 512) * 5 + (i * 7919 % 31)) as u8)
            .collect();
        let deadline = Deadline::new(None);
        encode(
            &image(&pixels, 512, 512),
            92,
            &[],
            JpegEncoder::Jpegli,
            &deadline,
        )
        .unwrap()
    }

    /// The paths, under tests/fixtures, of every .jpg in it and its folders, sorted.
    fn jpeg_fixtures() -> Vec<String> {
        fn walk(root: &std::path::Path, dir: &std::path::Path, found: &mut Vec<String>) {
            for entry in std::fs::read_dir(dir).unwrap() {
                let path = entry.unwrap().path();
                if path.is_dir() {
                    walk(root, &path, found);
                } else if path.extension().is_some_and(|e| e == "jpg") {
                    let name = path.strip_prefix(root).unwrap().to_str().unwrap();
                    found.push(name.replace('\\', "/"));
                }
            }
        }
        let root = std::path::PathBuf::from(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures"));
        let mut found = Vec::new();
        walk(&root, &root, &mut found);
        found.sort();
        found
    }

    /// Every JPEG fixture, a gray JPEG, and a progressive one (`sky.jpg` rewritten by mozjpeg).
    fn rewrite_inputs() -> Vec<(String, Vec<u8>)> {
        let deadline = Deadline::new(None);
        let sky = fixture("photos/sky.jpg");
        let progressive = transcode(&sky, &[], JpegEncoder::Jpegli, &deadline).unwrap();
        assert_eq!(frame_marker(&progressive), Some(0xC2));
        let mut inputs: Vec<_> = jpeg_fixtures()
            .into_iter()
            .map(|name| {
                let bytes = fixture(&name);
                (name, bytes)
            })
            .collect();
        inputs.push(("gray".into(), gray_jpeg()));
        inputs.push(("progressive".into(), progressive));
        inputs
    }

    /// With the "Pure-Rust JPEG encoder" setting, zenjpeg rewrites the JPEG (#200): the same
    /// coefficients, so the same pixels, as progressive scans. photo-caption.jpg falls back to
    /// mozjpeg, so the inputs zenjpeg itself rewrites are checked to be among them.
    #[test]
    fn zenjpeg_rewrites_every_jpeg_fixture_to_the_same_pixels() {
        let _hooks = no_hooks();
        let mut rewritten = Vec::new();
        for (name, input) in rewrite_inputs() {
            let deadline = Deadline::new(None);

            let output = transcode(&input, &[], JpegEncoder::Zenjpeg, &deadline).unwrap();

            let mozjpeg = transcode(&input, &[], JpegEncoder::Jpegli, &deadline).unwrap();
            // photo-caption.jpg has padding blocks: mozjpeg rewrites it.
            let zenjpeg = name != "mixed/photo-caption.jpg";
            assert_eq!(output != mozjpeg, zenjpeg, "{name}: zenjpeg wrote it");
            assert_eq!(frame_marker(&output), Some(0xC2), "{name}");
            let decode = |bytes: &[u8]| match crate::jpeg::decode_jpeg(bytes) {
                Ok(jpeg) => jpeg.rgb,
                Err(error) => panic!("{name}: {error}"),
            };
            assert!(decode(&output) == decode(&input), "{name}");
            if zenjpeg {
                rewritten.push(name);
            }
        }
        for name in [
            "cmyk.jpg",
            "photo-12mp.jpg",
            "photos/beach.jpg",
            "photos/sky.jpg",
            "gray",
            "progressive",
        ] {
            assert!(
                rewritten.iter().any(|n| n == name),
                "{name} not rewritten by zenjpeg"
            );
        }
    }

    /// The lossless rewrite with mozjpeg and with zenjpeg (#200): size and time, median of 3, on
    /// [`rewrite_inputs`] and on gray JPEGs from jpegli of the photos' luma. For
    /// docs/benchmarks/2026-12-05-pure-rust-jpeg.md; run in release mode with --ignored
    /// --nocapture.
    #[test]
    #[ignore = "benchmark; run in release mode with --ignored --nocapture"]
    fn lossless_rewrite_benchmark() {
        let _hooks = no_hooks();
        let mut inputs: Vec<(String, Vec<u8>)> = rewrite_inputs()
            .into_iter()
            .map(|(name, input)| (name.to_string(), input))
            .collect();
        for name in ["photo-12mp.jpg", "photos/sky.jpg", "photos/beach.jpg"] {
            let photo = crate::jpeg::decode_jpeg(&fixture(name)).unwrap();
            let luma: Vec<u8> = photo.rgb.iter().step_by(3).copied().collect();
            let gray = image(&luma, photo.width, photo.height);
            for quality in [92, 75] {
                let deadline = Deadline::new(None);
                let jpeg = encode(&gray, quality, &[], JpegEncoder::Jpegli, &deadline).unwrap();
                inputs.push((format!("{name}, gray, quality {quality}"), jpeg));
            }
        }
        let kb = |bytes: usize| bytes as f64 / 1000.0;
        println!(
            "| Input | Input size | mozjpeg | zenjpeg | Change | Writer | mozjpeg | zenjpeg |"
        );
        println!("|---|---:|---:|---:|---:|---|---:|---:|");
        for (name, input) in inputs {
            let run = |encoder| {
                let mut times = Vec::new();
                let mut output = Vec::new();
                for _ in 0..3 {
                    let start = std::time::Instant::now();
                    output = transcode(&input, &[], encoder, &Deadline::new(None)).unwrap();
                    times.push(start.elapsed());
                }
                times.sort();
                (output, times[1].as_millis())
            };
            let (mozjpeg, mozjpeg_ms) = run(JpegEncoder::Jpegli);
            let (zenjpeg, zenjpeg_ms) = run(JpegEncoder::Zenjpeg);
            let change = (zenjpeg.len() as f64 / mozjpeg.len() as f64 - 1.0) * 100.0;
            let writer = if zenjpeg == mozjpeg {
                "mozjpeg"
            } else {
                "zenjpeg"
            };
            println!(
                "| {name} | {:.1} KB | {:.1} KB | {:.1} KB | {change:+.1}% | {writer} | {mozjpeg_ms} ms | {zenjpeg_ms} ms |",
                kb(input.len()),
                kb(mozjpeg.len()),
                kb(zenjpeg.len()),
            );
        }
    }

    /// Every APPn and COM segment before the first scan, in order.
    fn app_segments(jpeg: &[u8]) -> Vec<(u8, Vec<u8>)> {
        let mut segments = Vec::new();
        let mut at = 2;
        while let [0xFF, marker, high, low, ..] = jpeg[at..] {
            let end = at + 2 + usize::from(u16::from_be_bytes([high, low]));
            if marker == 0xDA {
                break;
            }
            if matches!(marker, 0xE0..=0xEF | 0xFE) {
                segments.push((marker, jpeg[at + 4..end].to_vec()));
            }
            at = end;
        }
        segments
    }

    fn colors(width: u32, height: u32) -> Vec<u8> {
        (0..width * height * 3)
            .map(|i| (i * 7 % 251) as u8)
            .collect()
    }

    /// With the "Pure-Rust JPEG encoder" setting (#186), zenjpeg writes the JPEG: progressive,
    /// with the same segments as jpegli writes: the given ones in their order, after JFIF.
    #[test]
    fn zenjpeg_writes_a_progressive_jpeg_with_the_given_markers() {
        let _hooks = no_hooks();
        let pixels = colors(64, 48);
        let image = Image {
            pixels: &pixels,
            width: 64,
            height: 48,
            gray: false,
        };
        // Out of the order zenjpeg sorts segments into, with a Multi-Picture Format index,
        // which it leaves out of its own segments: an HDR JPEG's primary keeps its own, in its
        // place (#171).
        let markers = vec![
            (0xFE, b"a comment".to_vec()),
            (0xE2, b"MPF\0II*\0\x08\0\0\0".to_vec()),
            (0xE2, b"ICC_PROFILE\0\x01\x01fake profile".to_vec()),
            (0xE1, b"Exif\0\0MM\0*\0\0\0\x08\0\0".to_vec()),
            (0xEB, b"JP an unknown segment".to_vec()),
        ];

        let bytes = encode(
            &image,
            80,
            &markers,
            JpegEncoder::Zenjpeg,
            &Deadline::new(None),
        )
        .unwrap();

        assert_eq!(frame_marker(&bytes), Some(0xC2));
        let jpegli = encode(
            &image,
            80,
            &markers,
            JpegEncoder::Jpegli,
            &Deadline::new(None),
        );
        assert_eq!(app_segments(&bytes), app_segments(&jpegli.unwrap()));
        assert!(app_segments(&bytes).ends_with(&markers));
        let decoded = crate::jpeg::decode_jpeg(&bytes).unwrap();
        assert_eq!((decoded.width, decoded.height), (64, 48));
        assert_eq!(hooks::encodes(EncoderLibrary::Jpegli), 1);
        assert_eq!(hooks::encodes(EncoderLibrary::Mozjpeg), 0);
        assert_eq!(hooks::encodes(EncoderLibrary::Zenjpeg), 1);
    }

    /// The zenjpeg rewrite (#200) writes the same APPn and COM segments as mozjpeg's, on every
    /// input: JFIF or Adobe's color transform first, then the given ones in their order, the
    /// input's own left out. Among the given ones, out of the order zenjpeg sorts segments into,
    /// a Multi-Picture Format index, which an HDR JPEG's primary keeps in its place (#171).
    #[test]
    fn a_zenjpeg_rewrite_writes_the_same_segments_as_mozjpeg() {
        let _hooks = no_hooks();
        let markers = vec![
            (0xFE, b"a comment".to_vec()),
            (0xE2, b"MPF\0II*\0\x08\0\0\0".to_vec()),
            (0xE2, b"ICC_PROFILE\0\x01\x01fake profile".to_vec()),
            (0xE1, b"Exif\0\0MM\0*\0\0\0\x08\0\0".to_vec()),
            (0xEB, b"JP an unknown segment".to_vec()),
        ];
        for (name, input) in rewrite_inputs() {
            let deadline = Deadline::new(None);

            let zenjpeg = transcode(&input, &markers, JpegEncoder::Zenjpeg, &deadline).unwrap();

            let mozjpeg = transcode(&input, &markers, JpegEncoder::Jpegli, &deadline).unwrap();
            assert_eq!(app_segments(&zenjpeg), app_segments(&mozjpeg), "{name}");
            assert!(app_segments(&zenjpeg).ends_with(&markers), "{name}");
        }
    }

    /// `jpeg` with its JFIF and Adobe segments replaced by one Adobe segment with `transform`.
    fn with_adobe_transform(jpeg: &[u8], transform: u8) -> Vec<u8> {
        let mut at = 2;
        let mut out = vec![0xFF, 0xD8, 0xFF, 0xEE, 0, 14];
        out.extend_from_slice(b"Adobe\0\x64\0\0\0\0");
        out.push(transform);
        while let [0xFF, marker, high, low, ..] = jpeg[at..] {
            let end = at + 2 + usize::from(u16::from_be_bytes([high, low]));
            if marker == 0xDA {
                break;
            }
            if !matches!(marker, 0xE0 | 0xEE) {
                out.extend_from_slice(&jpeg[at..end]);
            }
            at = end;
        }
        out.extend_from_slice(&jpeg[at..]);
        out
    }

    /// An Adobe transform that libjpeg does not know for the number of components (3 without
    /// JFIF: 0 or 1; 4: 0 or 2) makes it warn, so mozjpeg refuses the rewrite; zenjpeg refuses
    /// it too, so the setting does not change which files are rewritten (#200).
    #[test]
    fn a_rewrite_refuses_an_adobe_transform_libjpeg_does_not_know() {
        let _hooks = no_hooks();
        for (name, transform) in [
            ("photos/sky.jpg", 2),
            ("photos/sky.jpg", 255),
            ("cmyk.jpg", 1),
            ("cmyk.jpg", 3),
        ] {
            let input = with_adobe_transform(&fixture(name), transform);
            for encoder in [JpegEncoder::Jpegli, JpegEncoder::Zenjpeg] {
                let deadline = Deadline::new(None);

                let result = transcode(&input, &[], encoder, &deadline);

                assert!(
                    matches!(result, Err(EncodeFailed)),
                    "{name} {transform} {encoder:?}"
                );
            }
        }
    }

    /// The transforms libjpeg knows still rewrite, with either library.
    #[test]
    fn a_rewrite_keeps_an_adobe_transform_libjpeg_knows() {
        let _hooks = no_hooks();
        for (name, transform) in [
            ("photos/sky.jpg", 0),
            ("photos/sky.jpg", 1),
            ("cmyk.jpg", 0),
            ("cmyk.jpg", 2),
        ] {
            let input = with_adobe_transform(&fixture(name), transform);
            for encoder in [JpegEncoder::Jpegli, JpegEncoder::Zenjpeg] {
                let deadline = Deadline::new(None);

                let result = transcode(&input, &[], encoder, &deadline);

                assert!(result.is_ok(), "{name} {transform} {encoder:?}");
            }
        }
    }

    /// 512 × 512 of smooth color: enough rows for zenjpeg to check its stop hook.
    fn gradient() -> Vec<u8> {
        (0..512u32 * 512)
            .flat_map(|i| [(i % 512 / 2) as u8, (i / 512 / 2) as u8, 128])
            .collect()
    }

    fn encode_gradient(deadline: &Deadline) -> Result<Vec<u8>, EncodeFailed> {
        let pixels = gradient();
        let image = Image {
            pixels: &pixels,
            width: 512,
            height: 512,
            gray: false,
        };
        encode(&image, 80, &[], JpegEncoder::Zenjpeg, deadline)
    }

    /// A cancel stops a zenjpeg encode at its next check, through zenjpeg's stop hook (#186);
    /// no other encoder starts in its place.
    #[test]
    fn a_cancel_stops_a_zenjpeg_encode() {
        let _hooks = no_hooks();
        let cancellation = crate::Cancellation::new();
        let deadline = Deadline::cancellable(None, cancellation.clone());
        cancellation.cancel();

        let output = encode_gradient(&deadline);

        assert!(matches!(output, Err(EncodeFailed)));
        for encoder in ALL {
            assert_eq!(hooks::encodes(encoder), 0, "{encoder:?}");
        }
    }

    /// A cancel stops a zenjpeg rewrite already under way at its next check (#200), and mozjpeg
    /// does not rewrite it in its place.
    #[test]
    fn a_cancel_stops_a_zenjpeg_rewrite() {
        let _hooks = no_hooks();
        let input = photo();
        transcode(&input, &[], JpegEncoder::Zenjpeg, &Deadline::new(None)).unwrap();
        let checks = hooks::checks();
        assert!(checks >= 4, "{checks} checks");
        let cancellation = crate::Cancellation::new();
        let deadline = Deadline::cancellable(None, cancellation.clone());
        hooks::cancel_at_check(checks / 2, cancellation);

        let output = transcode(&input, &[], JpegEncoder::Zenjpeg, &deadline);

        assert!(matches!(output, Err(EncodeFailed)));
        assert_eq!(
            hooks::checks(),
            2 * checks - checks / 2,
            "stopped at the cancel"
        );
    }

    /// A budget that runs out does not stop the encode: the quality search stops between
    /// trials, as with jpegli, so its last trial still has an output.
    #[test]
    fn a_budget_that_runs_out_lets_a_zenjpeg_encode_finish() {
        let _hooks = no_hooks();
        let deadline = Deadline::standing_still(std::time::Duration::ZERO);

        let output = encode_gradient(&deadline).unwrap();

        assert!(crate::jpeg::decode_jpeg(&output).is_ok());
    }
}
