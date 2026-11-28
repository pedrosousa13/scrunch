//! JPEG encoding through the C shims in csrc/: jpegli first, mozjpeg when jpegli fails.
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

/// Encodes with jpegli, or with mozjpeg when jpegli fails: progressive, optimized Huffman
/// tables, `quality` on the libjpeg 1–100 scale, and `markers` (APPn or COM segments) copied
/// into the output.
pub(crate) fn encode(
    image: &Image<'_>,
    quality: u8,
    markers: &[(u8, Vec<u8>)],
) -> Result<Vec<u8>, EncodeFailed> {
    encode_with(Encoder::Jpegli, image, quality, markers)
        .or_else(|_| encode_with(Encoder::Mozjpeg, image, quality, markers))
}

fn encode_with(
    encoder: Encoder,
    image: &Image<'_>,
    quality: u8,
    markers: &[(u8, Vec<u8>)],
) -> Result<Vec<u8>, EncodeFailed> {
    #[cfg(test)]
    if hooks::fails(encoder) {
        return Err(EncodeFailed);
    }
    let channels = if image.gray { 1 } else { 3 };
    if image.pixels.len() != image.width as usize * image.height as usize * channels {
        return Err(EncodeFailed);
    }
    let markers: Vec<ffi::Marker> = markers
        .iter()
        .map(|(marker, data)| ffi::Marker {
            marker: *marker,
            data: data.as_ptr(),
            len: data.len(),
        })
        .collect();
    let params = ffi::Params {
        pixels: image.pixels.as_ptr(),
        width: image.width,
        height: image.height,
        gray: c_int::from(image.gray),
        quality: c_int::from(quality),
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
    if status != 0 || out.is_null() {
        return Err(EncodeFailed);
    }
    // SAFETY: on success out points at len initialized bytes we own until we free them.
    let bytes = unsafe { std::slice::from_raw_parts(out, len) }.to_vec();
    // SAFETY: out came from the shim and is freed once.
    unsafe { ffi::scrunch_jpeg_free(out) };
    #[cfg(test)]
    hooks::record(encoder);
    Ok(bytes)
}

/// Test hooks: make an encoder fail, and count successful encodes per encoder.
#[cfg(test)]
pub(crate) mod hooks {
    use super::Encoder;
    use std::sync::Mutex;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

    static FAIL_JPEGLI: AtomicBool = AtomicBool::new(false);
    static FAIL_MOZJPEG: AtomicBool = AtomicBool::new(false);
    static JPEGLI_ENCODES: AtomicUsize = AtomicUsize::new(0);
    static MOZJPEG_ENCODES: AtomicUsize = AtomicUsize::new(0);
    /// Tests that touch the hooks hold this, so they do not see each other's settings.
    pub static LOCK: Mutex<()> = Mutex::new(());

    pub fn set_failing(jpegli: bool, mozjpeg: bool) {
        FAIL_JPEGLI.store(jpegli, Ordering::SeqCst);
        FAIL_MOZJPEG.store(mozjpeg, Ordering::SeqCst);
        JPEGLI_ENCODES.store(0, Ordering::SeqCst);
        MOZJPEG_ENCODES.store(0, Ordering::SeqCst);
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
    use super::{EncodeFailed, Encoder, Image, encode_with, hooks};

    /// Keeps the hook tests from making these encoders fail meanwhile.
    fn no_hooks() -> std::sync::MutexGuard<'static, ()> {
        hooks::LOCK.lock().unwrap_or_else(|e| e.into_inner())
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
            let result = encode_with(encoder, &image(&pixels, 70_000, 1), 80, &[]);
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
            let result = encode_with(encoder, &image(&pixels, 16, 16), 80, &markers);
            assert!(matches!(result, Err(EncodeFailed)), "{encoder:?}");
        }
    }

    #[test]
    fn output_that_outgrows_the_first_buffer_still_encodes() {
        let _hooks = no_hooks();
        let pixels = gray(16, 16);
        let markers = [(0xE1, vec![1; 60_000]), (0xE2, vec![2; 60_000])];
        for encoder in [Encoder::Jpegli, Encoder::Mozjpeg] {
            let bytes = encode_with(encoder, &image(&pixels, 16, 16), 80, &markers).unwrap();
            assert!(bytes.len() > 120_000, "{encoder:?}");
            assert!(crate::jpeg::decode_jpeg(&bytes).is_ok(), "{encoder:?}");
        }
    }
}
