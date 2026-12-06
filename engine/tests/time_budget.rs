//! The time budget is honored on the fixture set: every call returns within the budget plus
//! one step the search cannot interrupt (one encode), with valid output.
//!
//! The wall-clock tests are timing tests (see scripts/check-timing-tests.sh): they fail on a
//! loaded machine, so they run only in the Timing step of scripts/test.sh.
mod common;

use std::sync::Mutex;
use std::time::{Duration, Instant};

use common::{OVERRUN, decode_rgb, fixture, window_with_shadow, window_with_shadow_sized};
use scrunch_engine::{
    ImageFormat, MetadataPolicy, OptimizeOptions, Quality, UnchangedReason, convert, optimize,
};

const BUDGET: Duration = Duration::from_millis(1000);

/// Held by each wall-clock test here for its whole run. The test harness runs tests side by
/// side, and both of these tests use every core on large images: run together, an AVIF call on
/// photo.png took up to 1.6 s, against 1 s when run alone (#57).
static ONE_AT_A_TIME: Mutex<()> = Mutex::new(());

#[test]
#[ignore = "timing"]
fn timing_every_preset_returns_within_the_budget_on_the_fixture_set() {
    let _one = ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
    let inputs = ["screenshot.png", "photo.png", "photo-12mp.jpg"]
        .map(|name| (name, fixture(name)))
        .into_iter()
        // A Retina window screenshot with a transparent shadow: the lossy search with alpha.
        .chain([(
            "window with shadow",
            window_with_shadow("screenshots/code@2x.png"),
        )])
        // An opaque screenshot small enough that quantette runs after libimagequant.
        .chain([("code@1x.png", fixture("screenshots/code@1x.png"))])
        .map(|(name, input)| (name, input, BUDGET));
    // The largest screenshot a Mac makes (a 6K display, 6016 × 3384), with alpha. A
    // libimagequant call is a step the search cannot interrupt, and the metric stops only
    // between its scales, which take long at this size. Longer budgets too, so that the first
    // trial fits in some of them: on the opaque 6K screenshot below; with alpha the metric
    // takes about twice as long, and the first trial fits in none. In this test, not a separate one: tests run in parallel, and
    // a second heavy test would slow this one down.
    let six_k = window_with_shadow_sized("screenshots/code@2x.png", 6016, 3384);
    let six_k = [1000, 1250, 1500].map(|ms| {
        (
            "6K window with shadow",
            six_k.clone(),
            Duration::from_millis(ms),
        )
    });
    // A 6K screenshot with no alpha: libimagequant, then quantette when the budget has room.
    let opaque_six_k = screenshot_6k();
    let opaque_six_k = [1000, 1250, 1500].map(|ms| {
        (
            "6K screenshot",
            opaque_six_k.clone(),
            Duration::from_millis(ms),
        )
    });
    for (name, input, budget) in inputs.chain(six_k).chain(opaque_six_k) {
        for quality in [Quality::Lossless, Quality::Balanced, Quality::Smallest] {
            let start = Instant::now();
            let result = optimize(
                input.clone(),
                OptimizeOptions {
                    quality,
                    time_budget_ms: Some(budget.as_millis() as u64),
                    metadata: Default::default(),
                    shrink_hdr: true,
                    pure_rust_png: false,
                    own_png_quantizer: false,
                    pure_rust_webp: false,
                    pure_rust_jpeg: false,
                },
            )
            .unwrap();
            let elapsed = start.elapsed();

            assert!(
                elapsed <= budget + OVERRUN,
                "{name}, budget {budget:?}, {quality:?}: took {elapsed:?}"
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
#[ignore = "timing"]
fn timing_webp_and_avif_conversions_return_within_the_budget_up_to_6k() {
    let _one = ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
    let inputs = [
        ("screenshot.png", fixture("screenshot.png")),
        ("photo.png", fixture("photo.png")),
        ("photo-12mp.jpg", fixture("photo-12mp.jpg")),
        ("6K screenshot", screenshot_6k()),
    ];
    let mut slow = Vec::new();
    // WebP twice: with the "Pure-Rust WebP encoder" setting off and on (#185). Paste-time
    // conversions keep their 1 s budget with zenwebp too.
    let encoders = [
        (ImageFormat::WebP, false),
        (ImageFormat::WebP, true),
        (ImageFormat::Avif, false),
    ];
    for (name, input) in &inputs {
        for (format, pure_rust_webp) in encoders {
            for quality in [Quality::Lossless, Quality::Balanced, Quality::Smallest] {
                let start = Instant::now();
                let output = convert(
                    input.clone(),
                    format,
                    OptimizeOptions {
                        quality,
                        time_budget_ms: Some(BUDGET.as_millis() as u64),
                        metadata: Default::default(),
                        shrink_hdr: true,
                        pure_rust_png: false,
                        own_png_quantizer: false,
                        pure_rust_webp,
                        pure_rust_jpeg: false,
                    },
                )
                .unwrap();
                let elapsed = start.elapsed();

                if elapsed > BUDGET + OVERRUN {
                    let encoder = if pure_rust_webp { " (zenwebp)" } else { "" };
                    slow.push(format!(
                        "{name} {format:?}{encoder} {quality:?}: {elapsed:?}"
                    ));
                }
                decode_rgb(&output);
            }
        }
    }
    assert!(slow.is_empty(), "over the budget: {slow:#?}");
}

/// The "Pure-Rust JPEG encoder" setting (#186) keeps the 1 s budget: paste-time conversions
/// to JPEG (#7), and the JPEG quality search (a JPEG converted to JPEG is optimized). With the
/// setting off, the 6K screenshot took 1.85 s on the rig (a Ryzen 5 7600) at Balanced and
/// Smallest, before this change too; so this checks zenjpeg only.
#[test]
#[ignore = "timing"]
fn timing_jpeg_conversions_and_searches_return_within_the_budget_with_zenjpeg() {
    let _one = ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
    let inputs = [
        ("screenshot.png", fixture("screenshot.png")),
        ("photo.png", fixture("photo.png")),
        ("photo-12mp.jpg", fixture("photo-12mp.jpg")),
        ("6K screenshot", screenshot_6k()),
    ];
    let mut slow = Vec::new();
    for (name, input) in &inputs {
        for quality in [Quality::Lossless, Quality::Balanced, Quality::Smallest] {
            let options = OptimizeOptions {
                quality,
                time_budget_ms: Some(BUDGET.as_millis() as u64),
                metadata: Default::default(),
                shrink_hdr: true,
                pure_rust_png: false,
                own_png_quantizer: false,
                pure_rust_webp: false,
                pure_rust_jpeg: true,
            };
            let start = Instant::now();
            let output = convert(input.clone(), ImageFormat::Jpeg, options).unwrap();
            let elapsed = start.elapsed();

            if elapsed > BUDGET + OVERRUN {
                slow.push(format!("{name} {quality:?}: {elapsed:?}"));
            }
            decode_rgb(&output);
        }
    }
    assert!(slow.is_empty(), "over the budget: {slow:#?}");
}

/// With all metadata kept: removing metadata needs no time, so it would still be a result.
#[test]
fn with_no_time_left_the_input_comes_back_out_of_time() {
    let input = fixture("screenshot.png");

    let result = optimize(
        input.clone(),
        OptimizeOptions {
            quality: Quality::Balanced,
            time_budget_ms: Some(0),
            metadata: MetadataPolicy {
                remove_location: false,
                keep_other: true,
            },
            shrink_hdr: true,
            pure_rust_png: false,
            own_png_quantizer: false,
            pure_rust_webp: false,
            pure_rust_jpeg: false,
        },
    )
    .unwrap();

    assert_eq!(result.bytes, input);
    assert_eq!(
        result.report.unchanged_reason,
        Some(UnchangedReason::OutOfTime)
    );
}
