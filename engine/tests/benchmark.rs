//! Speed, size and score on the fixture set. Run it in release mode and read the table. The
//! fixture-set table is not a gate; the first tier's time is (#28).
//!
//!     cargo test --release -p scrunch-engine --test benchmark -- --ignored --nocapture --test-threads 1
mod common;

use std::time::{Duration, Instant};

use common::fixture;
use scrunch_engine::{OptimizeOptions, Quality, optimize, optimize_fast};

/// ADR-0002: the first result is on the clipboard within 150 ms of the copy.
const FIRST_RESULT_BUDGET: Duration = Duration::from_millis(150);

#[test]
#[ignore = "benchmark; run in release mode with --ignored --nocapture"]
fn first_tier_is_within_150_ms_on_the_screenshot() {
    let input = fixture("screenshot.png");
    // The decoder helper stays warm between copies, so the first, cold call is not counted.
    let cold = Instant::now();
    optimize_fast(input.clone()).unwrap();
    let cold = cold.elapsed();
    let mut times: Vec<Duration> = (0..7)
        .map(|_| {
            let start = Instant::now();
            let result = optimize_fast(input.clone()).unwrap();
            assert!(result.report.changed);
            start.elapsed()
        })
        .collect();
    times.sort();
    let median = times[times.len() / 2];
    let output = optimize_fast(input.clone()).unwrap().report.output_size;
    println!(
        "first tier, screenshot.png: {} KB -> {} KB; median {median:?}, max {:?}, cold {cold:?}",
        input.len() / 1000,
        output / 1000,
        times[times.len() - 1],
    );
    assert!(median <= FIRST_RESULT_BUDGET, "first tier took {median:?}");
}

#[test]
#[ignore = "benchmark; run in release mode with --ignored --nocapture"]
fn fixture_set_benchmark() {
    let budget = std::env::var("BUDGET_MS").ok().and_then(|b| b.parse().ok());
    println!("time budget: {budget:?} ms");
    println!("| Fixture | Input | Preset | Output | Score | Time |");
    println!("|---|---:|---|---:|---:|---:|");
    for name in ["screenshot.png", "photo.png", "photo-12mp.jpg"] {
        let input = fixture(name);
        for quality in [Quality::Lossless, Quality::Balanced, Quality::Smallest] {
            let start = Instant::now();
            let result = optimize(
                input.clone(),
                OptimizeOptions {
                    quality,
                    time_budget_ms: budget,
                },
            )
            .unwrap();
            let ms = start.elapsed().as_millis();
            let report = result.report;
            let output = match report.unchanged_reason {
                Some(reason) => format!("unchanged ({reason:?})"),
                None => format!("{} KB", report.output_size / 1000),
            };
            println!(
                "| {name} | {} KB | {quality:?} | {output} | {:.1} | {ms} ms |",
                report.input_size / 1000,
                report.score,
            );
        }
    }
}
