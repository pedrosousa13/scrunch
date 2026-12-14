//! Fit under in WebP and AVIF (#246): a PNG or JPEG fitted under a byte limit in the format a
//! Convert made, from the original's pixels. These tests read the output with no macOS decoder,
//! so they run on Linux too.

mod common;

use common::{fixture, is_avif, is_webp};
use scrunch_engine::{
    Cancellation, FitOutcome, FitResult, ImageFormat, OptimizeOptions, convert, fit_under_as,
};

const FORMATS: [ImageFormat; 2] = [ImageFormat::WebP, ImageFormat::Avif];

/// A photo JPEG, 1600 × 1066, and a photo PNG, 1920 × 1440.
fn photos() -> [(&'static str, Vec<u8>); 2] {
    [
        ("sky.jpg", fixture("photos/sky.jpg")),
        ("photo.png", fixture("photo.png")),
    ]
}

fn fit(input: &[u8], format: ImageFormat, max_bytes: u64) -> FitResult {
    fit_under_as(
        input.to_vec(),
        format,
        max_bytes,
        OptimizeOptions::default(),
        Cancellation::new(),
    )
    .unwrap()
}

fn is_format(bytes: &[u8], format: ImageFormat) -> bool {
    match format {
        ImageFormat::WebP => is_webp(bytes),
        ImageFormat::Avif => is_avif(bytes),
        _ => unreachable!(),
    }
}

/// The width and height of a WebP, from image-webp, or of an AVIF, from its `ispe` property.
fn size(bytes: &[u8]) -> (u32, u32) {
    if is_webp(bytes) {
        let decoder = image_webp::WebPDecoder::new(std::io::Cursor::new(bytes)).unwrap();
        return decoder.dimensions();
    }
    // `ispe` is a full box: version and flags, then the width and the height.
    let at = bytes.windows(4).position(|w| w == b"ispe").unwrap() + 8;
    let u32_at = |at: usize| u32::from_be_bytes(bytes[at..at + 4].try_into().unwrap());
    (u32_at(at), u32_at(at + 4))
}

fn input_size(bytes: &[u8]) -> (u32, u32) {
    let decoded = common::decode_rgb(bytes);
    (decoded.width as u32, decoded.height as u32)
}

#[test]
fn a_photo_fits_under_a_limit_below_its_convert_result_at_full_size() {
    for (name, photo) in photos() {
        for format in FORMATS {
            let converted = convert(photo.clone(), format, OptimizeOptions::default()).unwrap();
            let limit = converted.len() as u64 * 7 / 10;

            let result = fit(&photo, format, limit);

            assert_eq!(
                result.outcome,
                FitOutcome::Fitted { downscaled: false },
                "{name} {format:?}"
            );
            assert!(
                result.bytes.len() as u64 <= limit,
                "{name} {format:?}: {} bytes over {limit}",
                result.bytes.len()
            );
            assert!(is_format(&result.bytes, format), "{name} {format:?}");
            assert_eq!(size(&result.bytes), input_size(&photo), "{name} {format:?}");
        }
    }
}

/// 15 KB is far below the lowest quality at full size for either photo, in either format.
#[test]
fn a_limit_the_lowest_quality_cannot_meet_gives_a_smaller_size_with_the_aspect_ratio_kept() {
    let limit = 15_000;
    for (name, photo) in photos() {
        let (width, height) = input_size(&photo);
        for format in FORMATS {
            let result = fit(&photo, format, limit);

            assert_eq!(
                result.outcome,
                FitOutcome::Fitted { downscaled: true },
                "{name} {format:?}"
            );
            assert!(result.bytes.len() as u64 <= limit, "{name} {format:?}");
            assert!(is_format(&result.bytes, format), "{name} {format:?}");
            let (w, h) = size(&result.bytes);
            assert!(w < width && h < height, "{name} {format:?}: {w} × {h}");
            let ratio = f64::from(w) / f64::from(h);
            let original = f64::from(width) / f64::from(height);
            assert!(
                (ratio - original).abs() < 0.02,
                "{name} {format:?}: {w} × {h}"
            );
        }
    }
}

#[test]
fn a_limit_no_size_can_meet_does_not_fit_and_the_input_stays() {
    let photo = fixture("photos/sky.jpg");
    for format in FORMATS {
        let result = fit(&photo, format, 100);

        assert_eq!(result.outcome, FitOutcome::DoesNotFit, "{format:?}");
        assert_eq!(result.bytes, photo, "{format:?}");
    }
}

#[test]
fn a_cancelled_fit_returns_the_input() {
    let photo = fixture("photos/sky.jpg");
    for format in FORMATS {
        let cancellation = Cancellation::new();
        cancellation.cancel();

        let result = fit_under_as(
            photo.clone(),
            format,
            10_000,
            OptimizeOptions::default(),
            cancellation,
        )
        .unwrap();

        assert_eq!(result.outcome, FitOutcome::Cancelled, "{format:?}");
        assert_eq!(result.bytes, photo, "{format:?}");
    }
}
