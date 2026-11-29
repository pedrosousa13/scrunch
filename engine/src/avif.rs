//! AVIF with ravif and rav1e (ADR-0001): a lossy quality search for every image (#6). The
//! engine's own output is decoded to score it, with avif-parse for the container and rav1d, a
//! pure-Rust port of dav1d, for the AV1 data.

use std::ops::RangeInclusive;
use std::ptr::NonNull;

use rav1d::include::dav1d::data::Dav1dData;
use rav1d::include::dav1d::dav1d::{Dav1dContext, Dav1dSettings};
use rav1d::include::dav1d::headers::{DAV1D_PIXEL_LAYOUT_I400, DAV1D_PIXEL_LAYOUT_I444};
use rav1d::include::dav1d::picture::Dav1dPicture;
use rav1d::src::lib::{
    dav1d_close, dav1d_data_create, dav1d_data_unref, dav1d_default_settings, dav1d_get_picture,
    dav1d_open, dav1d_picture_unref, dav1d_send_data,
};
use ravif::{BitDepth, Encoder, Img, RGBA8};

/// rav1e speed, 0 (slowest) to 10. See the time budget section of
/// docs/benchmarks/2026-11-29-webp-avif.md: at 10 one trial of a 2880 × 1800 screenshot
/// (encode, decode, score) takes about 0.3 s on an M3 Pro, so the search fits the app's 1 s
/// budget. Speed 8 takes three times as long per encode for files about a quarter smaller.
const SPEED: u8 = 10;

/// The ravif quality settings the lossy search covers. Above 95 the files grow fast for little
/// gain: on the fixtures 100 is three to four times larger for 2 to 5 more SSIMULACRA2 points.
pub(crate) const QUALITIES: RangeInclusive<u8> = 30..=95;
/// The top of ravif's quality range: the search's last resort when nothing up to 95 passes.
pub(crate) const QUALITY_TOP: u8 = 100;

/// Encodes RGBA8 pixels, rows with no padding, at a ravif quality from 1 to 100. Opaque images
/// get no alpha channel. Always 10-bit, 4:4:4, BT.601 full range.
pub(crate) fn encode(rgba: &[u8], width: u32, height: u32, quality: u8) -> Option<Vec<u8>> {
    let quality = f32::from(quality.clamp(1, 100));
    let (chunks, []) = rgba.as_chunks::<4>() else {
        return None;
    };
    if chunks.len() != width as usize * height as usize {
        return None;
    }
    const { assert!(size_of::<RGBA8>() == 4 && align_of::<RGBA8>() == 1) };
    // SAFETY: RGBA8 is four u8 fields in r, g, b, a order (repr(C)), with the size and
    // alignment of [u8; 4], so the pixels are viewed in place rather than copied.
    let pixels =
        unsafe { std::slice::from_raw_parts(chunks.as_ptr().cast::<RGBA8>(), chunks.len()) };
    let image = Img::new(pixels, width as usize, height as usize);
    Encoder::new()
        .with_quality(quality)
        .with_alpha_quality(quality)
        .with_speed(SPEED)
        .with_bit_depth(BitDepth::Ten)
        .encode_rgba(image)
        .ok()
        .map(|encoded| encoded.avif_file)
}

/// Decodes an AVIF the engine wrote, to RGBA8. None when it does not decode, or is not what
/// [`encode`] writes.
pub(crate) fn decode(bytes: &[u8]) -> Option<Vec<u8>> {
    let avif = avif_parse::read_avif(&mut std::io::Cursor::new(bytes)).ok()?;
    let color = decode_av1(&avif.primary_item)?;
    if color.layout != DAV1D_PIXEL_LAYOUT_I444 || color.planes.len() != 3 {
        return None;
    }
    let alpha = match &avif.alpha_item {
        Some(item) => {
            let alpha = decode_av1(item)?;
            let fits = alpha.layout == DAV1D_PIXEL_LAYOUT_I400
                && (alpha.width, alpha.height) == (color.width, color.height);
            fits.then_some(alpha)?.planes.into_iter().next()
        }
        None => None,
    };
    let [y, cb, cr] = &color.planes[..] else {
        return None;
    };
    let mut rgba = Vec::with_capacity(y.len() * 4);
    for i in 0..y.len() {
        let [r, g, b] = ycbcr_to_rgb(y[i], cb[i], cr[i]);
        let a = alpha
            .as_ref()
            .map_or(255, |a| ten_to_eight(f32::from(a[i])));
        rgba.extend_from_slice(&[r, g, b, a]);
    }
    Some(rgba)
}

/// BT.601 luma weights, as ravif uses them.
const KR: f32 = 0.299;
const KB: f32 = 0.114;

/// Full-range 10-bit BT.601 YCbCr to 8-bit RGB, the inverse of ravif's conversion.
fn ycbcr_to_rgb(y: u16, cb: u16, cr: u16) -> [u8; 3] {
    let (y, cb, cr) = (f32::from(y), f32::from(cb) - 512.0, f32::from(cr) - 512.0);
    let r = y + 2.0 * (1.0 - KR) * cr;
    let b = y + 2.0 * (1.0 - KB) * cb;
    let g = (y - KR * r - KB * b) / (1.0 - KR - KB);
    [r, g, b].map(ten_to_eight)
}

fn ten_to_eight(v: f32) -> u8 {
    (v * 255.0 / 1023.0).round().clamp(0.0, 255.0) as u8
}

/// One decoded AV1 frame: its planes, 16 bits per sample, rows with no padding.
struct Frame {
    width: usize,
    height: usize,
    layout: u32,
    planes: Vec<Vec<u16>>,
}

/// Decodes the one frame of an AV1 still image with rav1d, on all cores. Only 10-bit
/// frames are accepted: the only kind [`encode`] writes, and the only kind this build of rav1d
/// decodes.
fn decode_av1(obus: &[u8]) -> Option<Frame> {
    // SAFETY: rav1d's C API, used as dav1d documents it. Every out-pointer is a live local.
    // The context, data and picture are released on every path below, once each.
    unsafe {
        let mut settings = std::mem::MaybeUninit::<Dav1dSettings>::uninit();
        dav1d_default_settings(NonNull::new(settings.as_mut_ptr())?);
        let mut settings = settings.assume_init();
        // 0: one thread per core. ravif writes many tiles, which decode in parallel.
        settings.n_threads = 0;
        settings.max_frame_delay = 1;
        let mut context: Option<Dav1dContext> = None;
        if dav1d_open(NonNull::new(&mut context), NonNull::new(&mut settings)).0 != 0 {
            return None;
        }
        let mut data = Dav1dData::default();
        let buffer = dav1d_data_create(NonNull::new(&mut data), obus.len());
        let mut picture = Dav1dPicture::default();
        let decoded = !buffer.is_null() && {
            std::ptr::copy_nonoverlapping(obus.as_ptr(), buffer, obus.len());
            dav1d_send_data(context, NonNull::new(&mut data)).0 == 0
                && dav1d_get_picture(context, NonNull::new(&mut picture)).0 == 0
        };
        let frame = decoded.then(|| read_planes(&picture)).flatten();
        dav1d_picture_unref(NonNull::new(&mut picture));
        dav1d_data_unref(NonNull::new(&mut data));
        dav1d_close(NonNull::new(&mut context));
        frame
    }
}

/// Copies a decoded picture's planes out.
///
/// # Safety
///
/// `picture` must be a picture rav1d returned, not yet released.
unsafe fn read_planes(picture: &Dav1dPicture) -> Option<Frame> {
    let (width, height) = (
        usize::try_from(picture.p.w).ok()?,
        usize::try_from(picture.p.h).ok()?,
    );
    if picture.p.bpc != 10 {
        return None;
    }
    let layout = picture.p.layout;
    let count = if layout == DAV1D_PIXEL_LAYOUT_I400 {
        1
    } else if layout == DAV1D_PIXEL_LAYOUT_I444 {
        3
    } else {
        return None;
    };
    let mut planes = Vec::with_capacity(count);
    for (i, data) in picture.data.iter().take(count).enumerate() {
        let data = data.as_ref()?.as_ptr().cast::<u16>();
        // Strides are in bytes: index 0 for luma, 1 for both chroma planes.
        let stride = usize::try_from(picture.stride[usize::from(i > 0)]).ok()? / 2;
        if stride < width {
            return None;
        }
        let mut plane = Vec::with_capacity(width * height);
        for row in 0..height {
            // SAFETY: rav1d allocates `height` rows of `stride` bytes for each plane.
            let row = unsafe { std::slice::from_raw_parts(data.add(row * stride), width) };
            plane.extend_from_slice(row);
        }
        planes.push(plane);
    }
    Some(Frame {
        width,
        height,
        layout,
        planes,
    })
}
