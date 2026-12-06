//! JPEG encoding through the C shims in csrc/: jpegli first, mozjpeg when jpegli fails; or, with
//! the "Pure-Rust JPEG encoder" setting, zenjpeg (#186). And the lossless rewrite of a JPEG's
//! coefficients with mozjpeg, whatever the setting.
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

/// Stops a zenjpeg encode once the search is cancelled, but not when the budget runs out.
struct UntilCancelled<'a>(&'a Deadline);

impl enough::Stop for UntilCancelled<'_> {
    fn check(&self) -> Result<(), enough::StopReason> {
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
/// with optimized Huffman tables (jpegtran-style, with mozjpeg), and `markers` (APPn or COM
/// segments) copied into the output.
pub(crate) fn transcode(input: &[u8], markers: &[(u8, Vec<u8>)]) -> Result<Vec<u8>, EncodeFailed> {
    #[cfg(test)]
    if hooks::transcode_fails() {
        return Err(EncodeFailed);
    }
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
    use std::sync::Mutex;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

    static FAIL_JPEGLI: AtomicBool = AtomicBool::new(false);
    static FAIL_MOZJPEG: AtomicBool = AtomicBool::new(false);
    static FAIL_ZENJPEG: AtomicBool = AtomicBool::new(false);
    static FAIL_TRANSCODE: AtomicBool = AtomicBool::new(false);
    static JPEGLI_ENCODES: AtomicUsize = AtomicUsize::new(0);
    static MOZJPEG_ENCODES: AtomicUsize = AtomicUsize::new(0);
    static ZENJPEG_ENCODES: AtomicUsize = AtomicUsize::new(0);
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

        let output = transcode(&input, &[]).unwrap();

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

        let output = transcode(&photo(), &[(0xFE, comment.clone())]).unwrap();

        let segments = crate::metadata::jpeg_metadata_segments(&output);
        assert_eq!(segments, vec![(0xFE, comment)]);
    }

    /// A file that libjpeg cannot read fails through error_exit, the shim's longjmp path.
    #[test]
    fn transcoding_a_file_that_is_not_a_jpeg_returns_an_error() {
        let _hooks = no_hooks();
        let result = transcode(b"not a jpeg at all", &[]);
        assert!(matches!(result, Err(EncodeFailed)));
    }

    /// A truncated file makes libjpeg warn and fill the rest with gray; that is not the same
    /// image, so it is an error.
    #[test]
    fn transcoding_a_truncated_jpeg_returns_an_error() {
        let _hooks = no_hooks();
        let input = photo();
        let result = transcode(&input[..input.len() / 2], &[]);
        assert!(matches!(result, Err(EncodeFailed)));
    }

    /// A test that panics with the rewrite set to fail must not leak that into the next one:
    /// the reset every hook test runs clears it.
    #[test]
    fn resetting_the_hooks_also_lets_the_rewrite_work_again() {
        let _hooks = no_hooks();
        hooks::set_transcode_failing(true);

        hooks::set_failing(false, false);

        assert!(transcode(&photo(), &[]).is_ok());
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
