//! A search can be cancelled from another thread (#28): a new copy or a pause ends the second
//! tier at once, so the helper is free for the next copy's first tier.
mod common;

use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

use common::fixture;
use scrunch_engine::{
    Cancellation, OptimizeOptions, Quality, UnchangedReason, optimize, optimize_cancellable,
};

/// Far longer than the search below takes when left alone.
const LONG_BUDGET_MS: u64 = 10_000;

#[test]
fn a_cancelled_search_returns_promptly_with_the_input_unchanged() {
    let input = fixture("screenshot.png");
    let cancellation = Cancellation::new();
    let options = OptimizeOptions {
        quality: Quality::Smallest,
        time_budget_ms: Some(LONG_BUDGET_MS),
        metadata: Default::default(),
    };

    let search = {
        let (input, cancellation) = (input.clone(), Arc::clone(&cancellation));
        thread::spawn(move || optimize_cancellable(input, options, cancellation))
    };
    thread::sleep(Duration::from_millis(50));
    let cancelled = Instant::now();
    cancellation.cancel();
    let result = search.join().unwrap().unwrap();

    // At most the one step the search cannot interrupt: one oxipng compression at the
    // fastest level of the ladder, under 0.2 s on this screenshot.
    let waited = cancelled.elapsed();
    assert!(waited < Duration::from_millis(500), "took {waited:?}");
    assert_eq!(result.bytes, input);
    assert_eq!(
        result.report.unchanged_reason,
        Some(UnchangedReason::OutOfTime)
    );
}

#[test]
fn a_search_that_is_not_cancelled_finds_the_same_result_as_before() {
    let input = uncompressed_png(64, 64);
    let options = OptimizeOptions {
        quality: Quality::Balanced,
        time_budget_ms: None,
        metadata: Default::default(),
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
