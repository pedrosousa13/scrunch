//! Fit under (#121): the largest-quality result at or under a byte limit, downscaled only when
//! the lowest quality in the format is still too large.

mod common;

use std::sync::OnceLock;

use common::{decode_rgb, fixture};
use scrunch_engine::{Cancellation, FitOutcome, OptimizeOptions, fit_under};

/// The sizes the capsule offers, in the units `FileSize` shows: 1 MB is 1,000,000 bytes.
const LIMITS_MB: [u64; 4] = [1, 8, 10, 25];
const MB: u64 = 1_000_000;

/// A large photo JPEG: `photo-12mp.jpg` at twice its size (8064 × 6048, 49 MP), with a little
/// film grain, at quality 100: about the size a camera's full-resolution export has. Made once.
fn large_photo() -> &'static (Vec<u8>, u32, u32, Vec<u8>) {
    static PHOTO: OnceLock<(Vec<u8>, u32, u32, Vec<u8>)> = OnceLock::new();
    PHOTO.get_or_init(|| {
        let small = decode_rgb(&fixture("photo-12mp.jpg"));
        let (width, height) = (small.width * 2, small.height * 2);
        let mut rgb = Vec::with_capacity(width * height * 3);
        let mut seed = 0x9E37_79B9u32;
        for y in 0..height {
            for x in 0..width {
                let i = ((y / 2) * small.width + x / 2) * 3;
                for c in 0..3 {
                    seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                    let grain = (seed >> 29) as i16 - 4;
                    rgb.push((i16::from(small.pixels[i + c]) + grain).clamp(0, 255) as u8);
                }
            }
        }
        let jpeg = encode_jpeg(&rgb, width as u32, height as u32, 100);
        (jpeg, width as u32, height as u32, rgb)
    })
}

/// Encodes RGB8 pixels with zenjpeg, independently of the engine's encoder choice.
fn encode_jpeg(rgb: &[u8], width: u32, height: u32, quality: u8) -> Vec<u8> {
    use zenjpeg::encoder::{ChromaSubsampling, EncoderConfig, PixelLayout};
    EncoderConfig::ycbcr(quality, ChromaSubsampling::Quarter)
        .request()
        .encode_bytes(rgb, width, height, PixelLayout::Rgb8Srgb)
        .unwrap()
}

fn fit(input: &[u8], max_bytes: u64) -> scrunch_engine::FitResult {
    fit_under(
        input.to_vec(),
        max_bytes,
        OptimizeOptions::default(),
        Cancellation::new(),
    )
    .unwrap()
}

fn size(bytes: &[u8]) -> (usize, usize) {
    let decoded = decode_rgb(bytes);
    (decoded.width, decoded.height)
}

#[test]
fn a_large_photo_comes_out_at_or_under_each_limit() {
    let (photo, ..) = large_photo();
    assert!(
        photo.len() as u64 > 25 * MB,
        "the photo is {} bytes",
        photo.len()
    );

    for limit in LIMITS_MB.map(|mb| mb * MB) {
        let result = fit(photo, limit);

        assert!(
            matches!(result.outcome, FitOutcome::Fitted { .. }),
            "{limit}: {:?}",
            result.outcome
        );
        assert!(
            result.bytes.len() as u64 <= limit,
            "{limit}: {} bytes",
            result.bytes.len()
        );
        // The output is still a JPEG that decodes.
        assert!(result.bytes.starts_with(&[0xFF, 0xD8, 0xFF]));
        decode_rgb(&result.bytes);
    }
}

#[test]
fn a_result_already_under_the_limit_is_returned_unchanged() {
    let input = fixture("photo-12mp.jpg");

    let result = fit(&input, 8 * MB);

    assert_eq!(result.outcome, FitOutcome::UnderLimit);
    assert_eq!(result.bytes, input);
}

#[test]
fn downscaling_happens_only_when_quality_alone_cannot_reach_the_limit() {
    let (photo, width, height, rgb) = large_photo();
    let full_size = (*width as usize, *height as usize);
    // Independent of the engine: at full size, a middle quality fits 5 MB, below the preset's
    // own result (about 7 MB), and even the lowest quality the search covers (30) does not fit
    // 1 MB.
    assert!(encode_jpeg(rgb, *width, *height, 50).len() as u64 <= 5 * MB);
    assert!(encode_jpeg(rgb, *width, *height, 30).len() as u64 > MB);

    let by_quality = fit(photo, 5 * MB);
    assert_eq!(by_quality.outcome, FitOutcome::Fitted { downscaled: false });
    assert_eq!(size(&by_quality.bytes), full_size);
    // The best quality that fits: close to the limit, not far under it.
    assert!(
        by_quality.bytes.len() as u64 > 4 * MB,
        "{} bytes",
        by_quality.bytes.len()
    );

    let downscaled = fit(photo, MB);
    assert_eq!(downscaled.outcome, FitOutcome::Fitted { downscaled: true });
    let (w, h) = size(&downscaled.bytes);
    assert!(w < full_size.0 && h < full_size.1, "{w} × {h}");
    // The aspect ratio stays.
    let ratio = w as f64 / h as f64;
    assert!((ratio - 4.0 / 3.0).abs() < 0.01, "{w} × {h}");
}

#[test]
fn a_limit_nothing_can_reach_is_reported_and_the_input_stays() {
    let input = fixture("photo-12mp.jpg");

    let result = fit(&input, 100);

    assert_eq!(result.outcome, FitOutcome::DoesNotFit);
    assert_eq!(result.bytes, input);
}

#[test]
fn a_png_screenshot_fits_by_quality_and_a_png_photo_by_downscaling() {
    let screenshot = fixture("screenshot.png");
    assert!(screenshot.len() as u64 > MB);

    let result = fit(&screenshot, MB);

    assert_eq!(result.outcome, FitOutcome::Fitted { downscaled: false });
    assert!(result.bytes.len() as u64 <= MB);
    assert_eq!(size(&result.bytes), size(&screenshot));

    let photo = fixture("photo.png");
    let limit = 300_000;

    let result = fit(&photo, limit);

    assert_eq!(result.outcome, FitOutcome::Fitted { downscaled: true });
    assert!(result.bytes.len() as u64 <= limit);
    assert!(result.bytes.starts_with(b"\x89PNG"));
    let ((w, h), (pw, ph)) = (size(&result.bytes), size(&photo));
    assert!(w < pw && h < ph);
}

#[test]
fn a_cancelled_fit_returns_the_input() {
    let input = fixture("photo-12mp.jpg");
    let cancellation = Cancellation::new();
    cancellation.cancel();

    let result = fit_under(input.clone(), MB, OptimizeOptions::default(), cancellation).unwrap();

    assert_eq!(result.outcome, FitOutcome::Cancelled);
    assert_eq!(result.bytes, input);
}
