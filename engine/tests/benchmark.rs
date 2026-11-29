//! Speed, size and score on the fixture set. Run it in release mode and read the table. The
//! fixture-set table is not a gate; the first tier's time is (#28).
//!
//!     cargo test --release -p scrunch-engine --test benchmark -- --ignored --nocapture --test-threads 1
mod common;

use std::time::{Duration, Instant};

use common::{SCREENSHOTS, decode_rgb, fixture, ssimulacra2, window_with_shadow};
use scrunch_engine::{
    Candidate, ImageFormat, OptimizeOptions, Quality, convert, optimize, optimize_fast,
    palette_trial,
};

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

/// Calibrates Balanced on the realistic screenshots (#29). Per fixture: the lossless size; size
/// and score for fixed palette sizes, with and without dithering; what the search picks at
/// several targets; and the smallest JPEG that meets each target. No time budget.
///
///     cargo test --release -p scrunch-engine --test benchmark screenshot_calibration -- --ignored --nocapture
#[test]
#[ignore = "benchmark; run in release mode with --ignored --nocapture"]
fn screenshot_calibration() {
    let kb = |bytes: usize| format!("{:.1} KB", bytes as f64 / 1000.0);
    for (name, _, _) in SCREENSHOTS {
        for scale in [1, 2] {
            let file = format!("screenshots/{name}@{scale}x.png");
            let input = fixture(&file);
            let original = decode_rgb(&input);
            let run = |quality| {
                optimize(
                    input.clone(),
                    OptimizeOptions {
                        quality,
                        time_budget_ms: None,
                    },
                )
                .unwrap()
            };
            let lossless = run(Quality::Lossless).bytes.len();
            let pct = |bytes: usize| format!("{:.0}%", bytes as f64 * 100.0 / lossless as f64);
            println!(
                "\n### {file}\n\n{} × {}, {} as drawn.\n",
                original.width,
                original.height,
                kb(input.len())
            );
            println!("| Output | Size | % of lossless | SSIMULACRA2 |");
            println!("|---|---:|---:|---:|");
            println!("| Lossless PNG | {} | 100% | 100.0 |", kb(lossless));
            for dither in [false, true] {
                for size in [256, 128, 64, 32] {
                    let Candidate { bytes, score } = palette_trial(&input, size, dither).unwrap();
                    let label = if dither { "dithered" } else { "plain" };
                    println!(
                        "| {size} colors, {label} | {} | {} | {score:.1} |",
                        kb(bytes.len()),
                        pct(bytes.len())
                    );
                }
            }
            for target in [90.0, 85.0, 80.0, 70.0] {
                let result = run(Quality::Target { score: target });
                let picked = if result.report.score < 100.0 {
                    "palette"
                } else {
                    "lossless"
                };
                println!(
                    "| PNG search, target {target:.0} ({picked}) | {} | {} | {:.1} |",
                    kb(result.bytes.len()),
                    pct(result.bytes.len()),
                    result.report.score
                );
            }
            let jpeg = |quality| {
                convert(
                    input.clone(),
                    ImageFormat::Jpeg,
                    OptimizeOptions {
                        quality,
                        time_budget_ms: None,
                    },
                )
                .unwrap()
            };
            // At Lossless, convert encodes at the top of the quality range; it does the same
            // when no quality meets the target.
            let top = jpeg(Quality::Lossless);
            for target in [90.0, 85.0, 80.0] {
                let jpeg = jpeg(Quality::Target { score: target });
                let score = ssimulacra2(&original, &decode_rgb(&jpeg));
                let top_quality = if jpeg == top { ", top quality" } else { "" };
                println!(
                    "| JPEG, target {target:.0}{top_quality} | {} | {} | {score:.1} |",
                    kb(jpeg.len()),
                    pct(jpeg.len())
                );
            }
        }
    }
}

/// The lossy PNG search on the fixture set (#5) and the realistic screenshots (#29): at each
/// target, the size and score of what the search writes, and the median time of 3 runs. No time
/// budget. Then the same for window screenshots with a transparent shadow (see
/// `common::window_with_shadow`). Compares quantizers (#31): run it on each and compare sizes at
/// the same target.
///
///     cargo test --release -p scrunch-engine --test benchmark lossy_png_search -- --ignored --nocapture --test-threads 1
#[test]
#[ignore = "benchmark; run in release mode with --ignored --nocapture"]
fn lossy_png_search() {
    let screenshots: Vec<String> = SCREENSHOTS
        .iter()
        .flat_map(|(name, _, _)| [1, 2].map(|scale| format!("screenshots/{name}@{scale}x.png")))
        .collect();
    let opaque = ["screenshot.png", "photo.png"]
        .map(String::from)
        .into_iter()
        .chain(screenshots.clone())
        .map(|file| (file.clone(), fixture(&file)));
    let transparent = screenshots
        .into_iter()
        .map(|file| (format!("{file} with shadow"), window_with_shadow(&file)));
    println!("| Fixture | Target | Output | Score | Time |");
    println!("|---|---:|---:|---:|---:|");
    for (file, input) in opaque.chain(transparent) {
        for target in [85.0, 70.0] {
            let run = || {
                let start = Instant::now();
                let result = optimize(
                    input.clone(),
                    OptimizeOptions {
                        quality: Quality::Target { score: target },
                        time_budget_ms: None,
                    },
                )
                .unwrap();
                (result, start.elapsed())
            };
            let mut runs: Vec<_> = (0..3).map(|_| run()).collect();
            runs.sort_by_key(|(_, time)| *time);
            let (result, time) = &runs[1];
            let kind = if result.report.score < 100.0 {
                ""
            } else {
                " (lossless)"
            };
            println!(
                "| {file} | {target:.0} | {:.1} KB{kind} | {:.1} | {} ms |",
                result.bytes.len() as f64 / 1000.0,
                result.report.score,
                time.as_millis()
            );
        }
    }
}

/// WebP and AVIF against PNG and JPEG (#6). Per fixture and preset: the content the report
/// names, then for each format the output's size, its SSIMULACRA2 from the rust-av crate on the
/// output decoded with ImageIO (100 when lossless), and the time. The input's own format goes
/// through `optimize`, the others through `convert`. BUDGET_MS sets a time budget.
///
///     cargo test --release -p scrunch-engine --test benchmark webp_avif -- --ignored --nocapture
#[test]
#[ignore = "benchmark; run in release mode with --ignored --nocapture"]
fn webp_avif_benchmark() {
    let budget = std::env::var("BUDGET_MS").ok().and_then(|b| b.parse().ok());
    println!("time budget: {budget:?} ms");
    println!("| Fixture | Content | Preset | PNG | JPEG | WebP | AVIF |");
    println!("|---|---|---|---|---|---|---|");
    let screenshots = SCREENSHOTS.map(|(name, _, _)| format!("screenshots/{name}@2x.png"));
    let others = [
        "screenshot.png",
        "mixed/card-over-photo.png",
        "photo.png",
        "photo-12mp.jpg",
        "photos/sky.jpg",
    ]
    .map(String::from);
    for name in screenshots.iter().chain(&others) {
        let input = fixture(name);
        let original = decode_rgb(&input);
        let own = if input.starts_with(b"\x89PNG") {
            ImageFormat::Png
        } else {
            ImageFormat::Jpeg
        };
        for quality in [Quality::Balanced, Quality::Smallest] {
            let options = OptimizeOptions {
                quality,
                time_budget_ms: budget,
            };
            let content = optimize(input.clone(), options.clone())
                .unwrap()
                .report
                .content
                .unwrap();
            let cells: Vec<String> = [
                ImageFormat::Png,
                ImageFormat::Jpeg,
                ImageFormat::WebP,
                ImageFormat::Avif,
            ]
            .into_iter()
            .map(|format| {
                let start = Instant::now();
                let output = if format == own {
                    optimize(input.clone(), options.clone()).unwrap().bytes
                } else {
                    convert(input.clone(), format, options.clone()).unwrap()
                };
                let ms = start.elapsed().as_millis();
                let decoded = decode_rgb(&output);
                let score = if decoded.pixels == original.pixels {
                    100.0
                } else {
                    ssimulacra2(&original, &decoded)
                };
                format!(
                    "{:.1} KB, {score:.1}, {ms} ms",
                    output.len() as f64 / 1000.0
                )
            })
            .collect();
            println!(
                "| `{name}` | {content:?} | {quality:?} | {} |",
                cells.join(" | ")
            );
        }
    }
}
