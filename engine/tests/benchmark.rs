//! Speed, size and score on the fixture set. Not a gate: run it in release mode and read the
//! table.
//!
//!     cargo test --release -p scrunch-engine --test benchmark -- --ignored --nocapture
mod common;

use std::time::Instant;

use common::fixture;
use scrunch_engine::{OptimizeOptions, Quality, optimize};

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
