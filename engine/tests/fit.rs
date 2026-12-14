//! Fit under (#121): the largest-quality result at or under a byte limit, downscaled only when
//! the lowest quality in the format is still too large.

mod common;

use std::sync::OnceLock;

use common::{decode_rgb, fixture};
use scrunch_engine::{Cancellation, FitOutcome, OptimizeOptions, Quality, fit_under, optimize};
use zenjpeg::encoder::{ChromaSubsampling, EncoderConfig, PixelLayout};

/// The sizes the capsule offers, in the units `FileSize` shows: 1 MB is 1,000,000 bytes.
const LIMITS_MB: [u64; 4] = [1, 8, 10, 25];
const MB: u64 = 1_000_000;

/// A large photo JPEG: `photo-12mp.jpg` (4032 × 3024) with strong film grain, at quality 100
/// with no chroma subsampling: just over 25 MB, the largest limit, with the fewest pixels that
/// reach it, so the test stays quick. Made once.
fn large_photo() -> &'static Vec<u8> {
    static PHOTO: OnceLock<Vec<u8>> = OnceLock::new();
    PHOTO.get_or_init(|| {
        let photo = decode_rgb(&fixture("photo-12mp.jpg"));
        let mut seed = 0x9E37_79B9u32;
        let rgb: Vec<u8> = photo
            .pixels
            .iter()
            .map(|&value| {
                seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                let grain = ((seed >> 16) % 65) as i16 - 32;
                (i16::from(value) + grain).clamp(0, 255) as u8
            })
            .collect();
        encode_jpeg(
            &rgb,
            photo.width as u32,
            photo.height as u32,
            100,
            ChromaSubsampling::None,
        )
    })
}

/// Encodes RGB8 pixels with zenjpeg, independently of the engine's encoder choice.
fn encode_jpeg(
    rgb: &[u8],
    width: u32,
    height: u32,
    quality: u8,
    subsampling: ChromaSubsampling,
) -> Vec<u8> {
    EncoderConfig::ycbcr(quality, subsampling)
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
    let photo = large_photo();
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

/// An input already at or under the limit still gets the preset's own result, as the run that
/// shrank it did: after a smaller size, a larger one gives the run's result back, not the input.
#[test]
fn an_input_under_the_limit_gets_the_presets_own_result() {
    let input = fixture("photos/sky.jpg");
    let preset = optimize(input.clone(), OptimizeOptions::default()).unwrap();
    assert!(preset.report.changed && preset.bytes.len() < input.len());

    let result = fit(&input, input.len() as u64);

    assert_eq!(result.outcome, FitOutcome::Fitted { downscaled: false });
    assert_eq!(result.bytes, preset.bytes);
}

/// An input under the limit that the preset leaves as it is stays as it is: a screenshot
/// already shrunk at Lossless, fitted at Lossless.
#[test]
fn an_input_under_the_limit_the_preset_cannot_shrink_stays() {
    let lossless = OptimizeOptions {
        quality: Quality::Lossless,
        ..Default::default()
    };
    let input = optimize(fixture("screenshots/chart@1x.png"), lossless.clone())
        .unwrap()
        .bytes;
    assert!(
        !optimize(input.clone(), lossless.clone())
            .unwrap()
            .report
            .changed
    );

    let result = fit_under(
        input.clone(),
        input.len() as u64,
        lossless,
        Cancellation::new(),
    )
    .unwrap();

    assert_eq!(result.outcome, FitOutcome::UnderLimit);
    assert_eq!(result.bytes, input);
}

/// `photos/sky.jpg`, 1600 × 1066: a small photo, so each search is quick.
#[test]
fn downscaling_happens_only_when_quality_alone_cannot_reach_the_limit() {
    let photo = fixture("photos/sky.jpg");
    let decoded = decode_rgb(&photo);
    let full_size = (decoded.width, decoded.height);
    let (width, height) = (decoded.width as u32, decoded.height as u32);
    let at = |quality| {
        encode_jpeg(
            &decoded.pixels,
            width,
            height,
            quality,
            ChromaSubsampling::Quarter,
        )
        .len()
    };
    // Independent of the engine: at full size, a middle quality fits 150 KB, below the preset's
    // own result (about 250 KB), and even the lowest quality the search covers (30) does not
    // fit 60 KB.
    assert!(at(50) <= 150_000, "{}", at(50));
    assert!(at(30) > 60_000, "{}", at(30));

    let by_quality = fit(&photo, 150_000);
    assert_eq!(by_quality.outcome, FitOutcome::Fitted { downscaled: false });
    assert_eq!(size(&by_quality.bytes), full_size);
    // The best quality that fits: close to the limit, not far under it.
    assert!(
        by_quality.bytes.len() > 120_000,
        "{} bytes",
        by_quality.bytes.len()
    );

    let downscaled = fit(&photo, 60_000);
    assert_eq!(downscaled.outcome, FitOutcome::Fitted { downscaled: true });
    assert!(downscaled.bytes.len() <= 60_000);
    let (w, h) = size(&downscaled.bytes);
    assert!(w < full_size.0 && h < full_size.1, "{w} × {h}");
    // The aspect ratio stays.
    let ratio = w as f64 / h as f64;
    assert!((ratio - 1600.0 / 1066.0).abs() < 0.01, "{w} × {h}");
}

#[test]
fn a_limit_nothing_can_reach_is_reported_and_the_input_stays() {
    let input = fixture("photos/sky.jpg");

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

/// #246 gave the WebP and AVIF search a time budget; a JPEG's search is as before, so a budget
/// it runs out of changes nothing. The limit is below what the preset makes, so the search
/// runs.
#[test]
fn a_jpeg_fits_the_same_under_a_time_budget() {
    let photo = fixture("photos/sky.jpg");
    let limit = photo.len() as u64 / 4;
    let fit_with = |time_budget_ms| {
        let options = OptimizeOptions {
            time_budget_ms,
            ..Default::default()
        };
        fit_under(photo.clone(), limit, options, Cancellation::new()).unwrap()
    };

    let unbudgeted = fit_with(None);
    let budgeted = fit_with(Some(1));

    assert_eq!(unbudgeted.outcome, FitOutcome::Fitted { downscaled: false });
    assert_eq!(budgeted.outcome, unbudgeted.outcome);
    assert!(
        budgeted.bytes == unbudgeted.bytes,
        "the budget changed the output"
    );
}
