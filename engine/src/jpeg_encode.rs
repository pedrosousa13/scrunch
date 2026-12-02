//! JPEG encoding through the C shims in csrc/: jpegli first, mozjpeg when jpegli fails; and the
//! lossless rewrite of a JPEG's coefficients with mozjpeg.
//!
//! The shims catch the encoders' errors with setjmp/longjmp in C and return an error code, so
//! nothing unwinds through C or C++ frames.

use std::ffi::c_int;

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

/// Both encoders failed.
#[derive(Debug)]
pub(crate) struct EncodeFailed;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Encoder {
    Jpegli,
    Mozjpeg,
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

/// Encodes with jpegli, or with mozjpeg when jpegli fails, at [`EncodeSpeed::Full`]: `quality`
/// on the libjpeg 1–100 scale, and `markers` (APPn or COM segments) copied into the output.
pub(crate) fn encode(
    image: &Image<'_>,
    quality: u8,
    markers: &[(u8, Vec<u8>)],
) -> Result<Vec<u8>, EncodeFailed> {
    encode_at(image, quality, markers, EncodeSpeed::Full)
}

/// Like [`encode`], at `speed`.
pub(crate) fn encode_at(
    image: &Image<'_>,
    quality: u8,
    markers: &[(u8, Vec<u8>)],
    speed: EncodeSpeed,
) -> Result<Vec<u8>, EncodeFailed> {
    encode_with(Encoder::Jpegli, image, quality, markers, speed)
        .or_else(|_| encode_with(Encoder::Mozjpeg, image, quality, markers, speed))
}

fn encode_with(
    encoder: Encoder,
    image: &Image<'_>,
    quality: u8,
    markers: &[(u8, Vec<u8>)],
    speed: EncodeSpeed,
) -> Result<Vec<u8>, EncodeFailed> {
    #[cfg(test)]
    if hooks::fails(encoder) {
        return Err(EncodeFailed);
    }
    let channels = if image.gray { 1 } else { 3 };
    if image.pixels.len() != image.width as usize * image.height as usize * channels {
        return Err(EncodeFailed);
    }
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
    // SAFETY: params points at live buffers whose lengths match its fields (checked above);
    // the shim writes only to out and len, and on success hands over a malloc'd buffer.
    let status = unsafe {
        match encoder {
            Encoder::Jpegli => ffi::scrunch_jpegli_encode(&params, &mut out, &mut len),
            Encoder::Mozjpeg => ffi::scrunch_mozjpeg_encode(&params, &mut out, &mut len),
        }
    };
    let bytes = take_output(status, out, len)?;
    #[cfg(test)]
    hooks::record(encoder);
    Ok(bytes)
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
    use super::Encoder;
    use std::sync::Mutex;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

    static FAIL_JPEGLI: AtomicBool = AtomicBool::new(false);
    static FAIL_MOZJPEG: AtomicBool = AtomicBool::new(false);
    static FAIL_TRANSCODE: AtomicBool = AtomicBool::new(false);
    static JPEGLI_ENCODES: AtomicUsize = AtomicUsize::new(0);
    static MOZJPEG_ENCODES: AtomicUsize = AtomicUsize::new(0);
    /// Tests that touch the hooks hold this, so they do not see each other's settings.
    pub static LOCK: Mutex<()> = Mutex::new(());

    /// Sets which encoders fail, lets the lossless rewrite work, and zeroes the counts. Every
    /// hook test starts with this, so a test that panicked leaves nothing set for the next one.
    pub fn set_failing(jpegli: bool, mozjpeg: bool) {
        FAIL_JPEGLI.store(jpegli, Ordering::SeqCst);
        FAIL_MOZJPEG.store(mozjpeg, Ordering::SeqCst);
        FAIL_TRANSCODE.store(false, Ordering::SeqCst);
        JPEGLI_ENCODES.store(0, Ordering::SeqCst);
        MOZJPEG_ENCODES.store(0, Ordering::SeqCst);
    }

    /// Makes the lossless rewrite fail, until set back or reset by [`set_failing`].
    pub fn set_transcode_failing(failing: bool) {
        FAIL_TRANSCODE.store(failing, Ordering::SeqCst);
    }

    pub(super) fn transcode_fails() -> bool {
        FAIL_TRANSCODE.load(Ordering::SeqCst)
    }

    pub fn encodes(encoder: Encoder) -> usize {
        match encoder {
            Encoder::Jpegli => JPEGLI_ENCODES.load(Ordering::SeqCst),
            Encoder::Mozjpeg => MOZJPEG_ENCODES.load(Ordering::SeqCst),
        }
    }

    pub(super) fn fails(encoder: Encoder) -> bool {
        match encoder {
            Encoder::Jpegli => FAIL_JPEGLI.load(Ordering::SeqCst),
            Encoder::Mozjpeg => FAIL_MOZJPEG.load(Ordering::SeqCst),
        }
    }

    pub(super) fn record(encoder: Encoder) {
        match encoder {
            Encoder::Jpegli => JPEGLI_ENCODES.fetch_add(1, Ordering::SeqCst),
            Encoder::Mozjpeg => MOZJPEG_ENCODES.fetch_add(1, Ordering::SeqCst),
        };
    }
}

#[cfg(test)]
mod tests {
    use super::{EncodeFailed, EncodeSpeed, Encoder, Image, encode_with, hooks, transcode};

    /// Keeps the hook tests from making these encoders fail meanwhile, and clears whatever a
    /// hook test that panicked left set.
    fn no_hooks() -> std::sync::MutexGuard<'static, ()> {
        let lock = hooks::LOCK.lock().unwrap_or_else(|e| e.into_inner());
        hooks::set_failing(false, false);
        lock
    }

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

    /// The encoders reject a width over 65,500 in start_compress, through error_exit: the
    /// shim's longjmp path, before any output.
    #[test]
    fn a_width_over_the_jpeg_limit_returns_an_error_from_both_encoders() {
        let _hooks = no_hooks();
        let pixels = gray(70_000, 1);
        for encoder in [Encoder::Jpegli, Encoder::Mozjpeg] {
            let result = encode_with(
                encoder,
                &image(&pixels, 70_000, 1),
                80,
                &[],
                EncodeSpeed::Full,
            );
            assert!(matches!(result, Err(EncodeFailed)), "{encoder:?}");
        }
    }

    /// Two 60 KB segments grow the output buffer past its first 64 KB; a 70 KB one is over the
    /// 65,533-byte segment limit and fails after that growth. The error path must free the
    /// grown buffer exactly once.
    #[test]
    fn an_error_after_the_output_grew_returns_an_error_from_both_encoders() {
        let _hooks = no_hooks();
        let pixels = gray(16, 16);
        let markers = [
            (0xE1, vec![1; 60_000]),
            (0xE2, vec![2; 60_000]),
            (0xE3, vec![3; 70_000]),
        ];
        for encoder in [Encoder::Jpegli, Encoder::Mozjpeg] {
            let result = encode_with(
                encoder,
                &image(&pixels, 16, 16),
                80,
                &markers,
                EncodeSpeed::Full,
            );
            assert!(matches!(result, Err(EncodeFailed)), "{encoder:?}");
        }
    }

    #[test]
    fn output_that_outgrows_the_first_buffer_still_encodes() {
        let _hooks = no_hooks();
        let pixels = gray(16, 16);
        let markers = [(0xE1, vec![1; 60_000]), (0xE2, vec![2; 60_000])];
        for encoder in [Encoder::Jpegli, Encoder::Mozjpeg] {
            let bytes = encode_with(
                encoder,
                &image(&pixels, 16, 16),
                80,
                &markers,
                EncodeSpeed::Full,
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

    /// The fast settings (#10) give a sequential JPEG, from either encoder; the full ones a
    /// progressive one.
    #[test]
    fn the_fast_settings_encode_sequential_scans_in_both_encoders() {
        let _hooks = no_hooks();
        let pixels: Vec<u8> = (0..64 * 64 * 3).map(|i| (i * 7 % 251) as u8).collect();
        let image = Image {
            pixels: &pixels,
            width: 64,
            height: 64,
            gray: false,
        };
        for encoder in [Encoder::Jpegli, Encoder::Mozjpeg] {
            let fast = encode_with(encoder, &image, 95, &[], EncodeSpeed::Fast).unwrap();
            let full = encode_with(encoder, &image, 95, &[], EncodeSpeed::Full).unwrap();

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
}
