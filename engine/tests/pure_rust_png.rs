//! Pure-Rust PNG compression (#183): with zenflate as oxipng's deflate back end, every PNG the
//! engine writes is byte-identical to the one C libdeflate writes.
mod common;

use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

use common::{SCREENSHOTS, fixture};
use scrunch_engine::{
    Cancellation, MetadataPolicy, OptimizeOptions, Quality, UnchangedReason, compressions_running,
    optimize, optimize_cancellable, optimize_fast,
};

/// Every PNG fixture.
fn png_fixtures() -> Vec<(String, Vec<u8>)> {
    let mut names: Vec<String> = [
        "screenshot.png",
        "photo.png",
        "mixed/article-with-photo.png",
        "mixed/card-over-photo.png",
        "mixed/photo-viewer.png",
    ]
    .map(String::from)
    .to_vec();
    for (name, _, _) in SCREENSHOTS {
        names.push(format!("screenshots/{name}@1x.png"));
        names.push(format!("screenshots/{name}@2x.png"));
    }
    names
        .into_iter()
        .map(|name| {
            let bytes = fixture(&name);
            (name, bytes)
        })
        .collect()
}

/// oxipng on `input` at preset `preset` and deflate level `level`, with C libdeflate or zenflate.
fn oxipng_at(input: &[u8], preset: u8, level: u8, zenflate: bool) -> Vec<u8> {
    let mut opts = oxipng::Options::from_preset(preset);
    opts.deflater = if zenflate {
        oxipng::Deflater::Zenflate { compression: level }
    } else {
        oxipng::Deflater::Libdeflater { compression: level }
    };
    oxipng::optimize_from_memory(input, &opts).unwrap()
}

/// The presets and levels the engine runs: the first tier's preset 0 at level 3, and the final
/// search's preset 2 at each level of its ladder. Preset 2 also runs the filter trials, at the
/// level oxipng picks from the main one.
const ENGINE_RUNS: [(u8, u8); 4] = [(0, 3), (2, 5), (2, 8), (2, 11)];

#[test]
fn zenflate_writes_the_same_png_as_libdeflate_at_every_level_the_engine_uses() {
    for (name, input) in png_fixtures() {
        for (preset, level) in ENGINE_RUNS {
            let libdeflate = oxipng_at(&input, preset, level, false);
            let zenflate = oxipng_at(&input, preset, level, true);
            assert!(
                libdeflate == zenflate,
                "{name}, preset {preset}, level {level}: {} bytes with libdeflate, {} with zenflate",
                libdeflate.len(),
                zenflate.len()
            );
        }
    }
}

#[test]
fn the_first_tier_is_the_same_with_pure_rust_png_compression() {
    for (name, input) in png_fixtures() {
        let libdeflate = optimize_fast(input.clone(), MetadataPolicy::default(), false).unwrap();
        let zenflate = optimize_fast(input, MetadataPolicy::default(), true).unwrap();
        assert!(libdeflate.bytes == zenflate.bytes, "{name}");
    }
}

#[test]
fn the_final_search_is_the_same_with_pure_rust_png_compression() {
    for (name, input) in png_fixtures() {
        for quality in [Quality::Lossless, Quality::Balanced, Quality::Smallest] {
            let options = |pure_rust_png| OptimizeOptions {
                quality,
                pure_rust_png,
                ..OptimizeOptions::default()
            };
            let libdeflate = optimize(input.clone(), options(false)).unwrap();
            let zenflate = optimize(input.clone(), options(true)).unwrap();
            assert!(libdeflate.bytes == zenflate.bytes, "{name} at {quality:?}");
        }
    }
}

/// Starts a lossless search of `screenshot.png` with no budget, so oxipng runs once at level 11
/// (about 2.4 s on the rig), and cancels it 300 ms into that run. Checks the search returns the
/// input unchanged, out of time, and returns how long it took to return after the cancel.
fn cancel_a_level_11_compression() -> Duration {
    let input = fixture("screenshot.png");
    let cancellation = Cancellation::new();
    let options = OptimizeOptions {
        quality: Quality::Lossless,
        pure_rust_png: true,
        ..OptimizeOptions::default()
    };
    let search = {
        let (input, cancellation) = (input.clone(), Arc::clone(&cancellation));
        thread::spawn(move || optimize_cancellable(input, options, cancellation))
    };
    while compressions_running() == 0 {
        thread::sleep(Duration::from_millis(1));
    }
    thread::sleep(Duration::from_millis(300));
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
fn a_search_cancelled_during_a_pure_rust_compression_returns_the_input_unchanged() {
    cancel_a_level_11_compression();
}

/// zenflate checks the cancel as it compresses, where libdeflate runs to its end. On the rig
/// this search returns about 10 ms after the cancel; with C libdeflate, about 2.1 s after it.
#[test]
#[ignore = "timing"]
fn timing_a_pure_rust_compression_stops_at_the_cancel() {
    let waited = cancel_a_level_11_compression();
    assert!(waited < Duration::from_millis(100), "took {waited:?}");
}
