//! A search can be cancelled from another thread (#28): a new copy or a pause ends the second
//! tier at once, so the helper is free for the next copy's first tier.
mod common;

use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use common::fixture;
use scrunch_engine::{
    Cancellation, OptimizeOptions, Quality, UnchangedReason, compressions_running, optimize,
    optimize_cancellable,
};

/// Far longer than the search below takes when left alone.
const LONG_BUDGET_MS: u64 = 10_000;

/// Cancels a search 50 ms in, checks it returns the input unchanged, and returns how long it
/// took to return after the cancel.
fn cancel_a_search() -> Duration {
    cancel_a_search_of(&fixture("screenshot.png"), LONG_BUDGET_MS, || {
        thread::sleep(Duration::from_millis(50))
    })
}

/// Tests that search hold this, so that [`compressions_running`] counts only their own.
static SEARCHING: Mutex<()> = Mutex::new(());

/// Searches `input` at Smallest under `budget_ms`, cancels it once `wait` returns, checks it
/// returns the input unchanged, and returns how long it took to return after the cancel.
fn cancel_a_search_of(input: &[u8], budget_ms: u64, wait: impl FnOnce()) -> Duration {
    cancel_a_search_with(input, budget_ms, false, wait)
}

/// [`cancel_a_search_of`], with the "Pure-Rust JPEG encoder" setting as `pure_rust_jpeg` (#186).
fn cancel_a_search_with(
    input: &[u8],
    budget_ms: u64,
    pure_rust_jpeg: bool,
    wait: impl FnOnce(),
) -> Duration {
    let _searching = SEARCHING.lock().unwrap_or_else(|e| e.into_inner());
    let input = input.to_vec();
    let cancellation = Cancellation::new();
    let options = OptimizeOptions {
        quality: Quality::Smallest,
        time_budget_ms: Some(budget_ms),
        metadata: Default::default(),
        shrink_hdr: true,
        pure_rust_png: false,
        own_png_quantizer: false,
        pure_rust_webp: false,
        pure_rust_jpeg,
    };

    let search = {
        let (input, cancellation) = (input.clone(), Arc::clone(&cancellation));
        thread::spawn(move || optimize_cancellable(input, options, cancellation))
    };
    wait();
    let cancelled = Instant::now();
    cancellation.cancel();
    let result = search.join().unwrap().unwrap();
    let waited = cancelled.elapsed();
    assert_eq!(result.bytes, input);
    assert_eq!(
        result.report.unchanged_reason,
        Some(UnchangedReason::OutOfTime)
    );
    waited
}

#[test]
fn a_cancelled_search_returns_the_input_unchanged() {
    cancel_a_search();
}

#[test]
#[ignore = "timing"]
fn timing_a_cancelled_search_returns_promptly() {
    let waited = cancel_a_search();
    // At most the one step the search cannot interrupt: one oxipng compression at the
    // fastest level of the ladder, under 0.2 s on this screenshot.
    assert!(waited < Duration::from_millis(500), "took {waited:?}");
}

/// The longest a search may take to return after a cancel that lands in a palette trial or a
/// JPEG quality search (#11): libimagequant, the metric and the encodes check the cancel
/// between their stages. An oxipng compression still runs to its end, so the cancels below
/// land when none runs.
const PROMPT: Duration = Duration::from_millis(250);

/// Cancels the search of a 3000 × 2000 gradient during its palette trials, and returns how
/// long it took to return after the cancel. Its palette trials (about 0.2 s each) run for
/// seconds; its first two compressions take about 0.35 s together, and in this budget the
/// third (about 2 s) does not start. The cancel lands once the compressions have ended.
fn cancel_during_a_palette_trial() -> Duration {
    cancel_a_search_of(&gradient_png(3000, 2000), 1200, || {
        until_a_compression_runs();
        // The deflate ladder runs one compression after another; it has ended when none has
        // run for a while.
        let mut idle = Instant::now();
        while idle.elapsed() < Duration::from_millis(100) {
            if compressions_running() > 0 {
                idle = Instant::now();
            }
            thread::sleep(Duration::from_millis(1));
        }
    })
}

/// Waits until an oxipng compression runs.
fn until_a_compression_runs() {
    while compressions_running() == 0 {
        thread::sleep(Duration::from_millis(1));
    }
}

/// Cancels the quality search of a 1600 × 1066 photo 100 ms in (it takes about 0.4 s), and
/// returns how long it took to return after the cancel.
fn cancel_during_a_jpeg_quality_search() -> Duration {
    cancel_during_a_jpeg_quality_search_with(false)
}

/// [`cancel_during_a_jpeg_quality_search`], with zenjpeg when `pure_rust_jpeg` (#186).
fn cancel_during_a_jpeg_quality_search_with(pure_rust_jpeg: bool) -> Duration {
    cancel_a_search_with(
        &fixture("photos/sky.jpg"),
        LONG_BUDGET_MS,
        pure_rust_jpeg,
        || thread::sleep(Duration::from_millis(100)),
    )
}

/// A quantizer stopped by the cancel is out of time, not an encode that failed. Under a long
/// budget the search of the gradient takes seconds; the cancel lands as its first compression
/// starts, alongside the first palette trial.
#[test]
fn a_search_cancelled_during_a_palette_trial_returns_the_input_unchanged() {
    cancel_a_search_of(
        &gradient_png(3000, 2000),
        LONG_BUDGET_MS,
        until_a_compression_runs,
    );
}

#[test]
fn a_search_cancelled_during_a_jpeg_quality_search_returns_the_input_unchanged() {
    cancel_during_a_jpeg_quality_search();
}

/// With the "Pure-Rust JPEG encoder" setting (#186), a cancel stops the zenjpeg encode that is
/// running at its next row, and the search returns the input unchanged.
#[test]
fn a_search_cancelled_during_a_zenjpeg_quality_search_returns_the_input_unchanged() {
    cancel_during_a_jpeg_quality_search_with(true);
}

#[test]
#[ignore = "timing"]
fn timing_a_search_cancelled_during_a_palette_trial_returns_promptly() {
    let waited = cancel_during_a_palette_trial();
    assert!(waited < PROMPT, "took {waited:?}");
}

#[test]
#[ignore = "timing"]
fn timing_a_search_cancelled_during_a_jpeg_quality_search_returns_promptly() {
    let waited = cancel_during_a_jpeg_quality_search();
    assert!(waited < PROMPT, "took {waited:?}");
}

#[test]
#[ignore = "timing"]
fn timing_a_search_cancelled_during_a_zenjpeg_quality_search_returns_promptly() {
    let waited = cancel_during_a_jpeg_quality_search_with(true);
    assert!(waited < PROMPT, "took {waited:?}");
}

#[test]
fn a_search_that_is_not_cancelled_finds_the_same_result_as_before() {
    let _searching = SEARCHING.lock().unwrap_or_else(|e| e.into_inner());
    let input = uncompressed_png(64, 64);
    let options = OptimizeOptions {
        quality: Quality::Balanced,
        time_budget_ms: None,
        metadata: Default::default(),
        shrink_hdr: true,
        pure_rust_png: false,
        own_png_quantizer: false,
        pure_rust_webp: false,
        pure_rust_jpeg: false,
    };

    let result = optimize_cancellable(input.clone(), options.clone(), Cancellation::new()).unwrap();

    assert!(result.report.changed);
    assert_eq!(result.bytes, optimize(input, options).unwrap().bytes);
}

/// A gradient with no deflate compression, so it has room to shrink.
fn uncompressed_png(width: u32, height: u32) -> Vec<u8> {
    let rgb: Vec<u8> = (0..height)
        .flat_map(|y| (0..width).flat_map(move |x| [x as u8, y as u8, 128]))
        .collect();
    let mut out = Vec::new();
    let mut encoder = png::Encoder::new(&mut out, width, height);
    encoder.set_color(png::ColorType::Rgb);
    encoder.set_compression(png::Compression::NoCompression);
    let mut writer = encoder.write_header().unwrap();
    writer.write_image_data(&rgb).unwrap();
    writer.finish().unwrap();
    out
}

/// An opaque RGB gradient, compressed by the png crate's default.
fn gradient_png(width: u32, height: u32) -> Vec<u8> {
    let rgb: Vec<u8> = (0..height)
        .flat_map(|y| {
            (0..width).flat_map(move |x| {
                [
                    (x * 255 / width) as u8,
                    (y * 255 / height) as u8,
                    ((x + y) * 255 / (width + height)) as u8,
                ]
            })
        })
        .collect();
    let mut out = Vec::new();
    let mut encoder = png::Encoder::new(&mut out, width, height);
    encoder.set_color(png::ColorType::Rgb);
    let mut writer = encoder.write_header().unwrap();
    writer.write_image_data(&rgb).unwrap();
    writer.finish().unwrap();
    out
}
