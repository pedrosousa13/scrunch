//! The time budget is honored on the fixture set: every call returns within the budget plus
//! one step the search cannot interrupt (one encode), with valid output.
mod common;

use std::time::{Duration, Instant};

use common::{decode_rgb, fixture};
use scrunch_engine::{ImageFormat, OptimizeOptions, Quality, UnchangedReason, convert, optimize};

const BUDGET: Duration = Duration::from_millis(1000);
/// The longest step the search does not interrupt: one jpegli encode of the 12 MP fixture
/// (about 300 ms), or one oxipng compression the estimate got wrong, plus scheduling noise.
const OVERRUN: Duration = Duration::from_millis(500);

#[test]
fn every_preset_returns_within_the_budget_on_the_fixture_set() {
    for name in ["screenshot.png", "photo.png", "photo-12mp.jpg"] {
        let input = fixture(name);
        for quality in [Quality::Lossless, Quality::Balanced, Quality::Smallest] {
            let start = Instant::now();
            let result = optimize(
                input.clone(),
                OptimizeOptions {
                    quality,
                    time_budget_ms: Some(BUDGET.as_millis() as u64),
                },
            )
            .unwrap();
            let elapsed = start.elapsed();

            assert!(
                elapsed <= BUDGET + OVERRUN,
                "{name} {quality:?}: took {elapsed:?}"
            );
            assert!(result.bytes.len() <= input.len(), "{name} {quality:?}");
            decode_rgb(&result.bytes);
        }
    }
}

/// A 6K screenshot (5760 × 3600): the 2880 × 1800 fixture with every pixel doubled.
fn screenshot_6k() -> Vec<u8> {
    let small = decode_rgb(&fixture("screenshot.png"));
    let (width, height) = (small.width * 2, small.height * 2);
    let mut rgb = Vec::with_capacity(width * height * 3);
    for y in 0..height {
        for x in 0..width {
            let at = ((y / 2) * small.width + x / 2) * 3;
            rgb.extend_from_slice(&small.pixels[at..at + 3]);
        }
    }
    let mut png = Vec::new();
    let mut encoder = png::Encoder::new(&mut png, width as u32, height as u32);
    encoder.set_color(png::ColorType::Rgb);
    encoder.set_compression(png::Compression::Fast);
    encoder
        .write_header()
        .unwrap()
        .write_image_data(&rgb)
        .unwrap();
    png
}

#[test]
fn webp_and_avif_conversions_return_within_the_budget_up_to_6k() {
    let inputs = [
        ("screenshot.png", fixture("screenshot.png")),
        ("photo.png", fixture("photo.png")),
        ("photo-12mp.jpg", fixture("photo-12mp.jpg")),
        ("6K screenshot", screenshot_6k()),
    ];
    let mut slow = Vec::new();
    for (name, input) in &inputs {
        for format in [ImageFormat::WebP, ImageFormat::Avif] {
            for quality in [Quality::Lossless, Quality::Balanced, Quality::Smallest] {
                let start = Instant::now();
                let output = convert(
                    input.clone(),
                    format,
                    OptimizeOptions {
                        quality,
                        time_budget_ms: Some(BUDGET.as_millis() as u64),
                    },
                )
                .unwrap();
                let elapsed = start.elapsed();

                if elapsed > BUDGET + OVERRUN {
                    slow.push(format!("{name} {format:?} {quality:?}: {elapsed:?}"));
                }
                decode_rgb(&output);
            }
        }
    }
    assert!(slow.is_empty(), "over the budget: {slow:#?}");
}

#[test]
fn with_no_time_left_the_input_comes_back_out_of_time() {
    let input = fixture("screenshot.png");

    let result = optimize(
        input.clone(),
        OptimizeOptions {
            quality: Quality::Balanced,
            time_budget_ms: Some(0),
        },
    )
    .unwrap();

    assert_eq!(result.bytes, input);
    assert_eq!(
        result.report.unchanged_reason,
        Some(UnchangedReason::OutOfTime)
    );
}
