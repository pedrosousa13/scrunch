//! Speed, size and score on the fixture set. Run it in release mode and read the table. The
//! fixture-set table is not a gate; the first tier's time is (#28).
//!
//!     cargo test --release -p scrunch-engine --test benchmark -- --ignored --nocapture --test-threads 1
mod common;

use std::time::{Duration, Instant};

use common::{SCREENSHOTS, decode_rgb, fixture, ssimulacra2, window_with_shadow};
use scrunch_engine::{
    BALANCED_SCORE, Candidate, ImageFormat, OptimizeOptions, Quality, SMALLEST_SCORE, convert,
    optimize, optimize_fast, palette_trial,
};

/// ADR-0002: the first result is on the clipboard within 150 ms of the copy.
const FIRST_RESULT_BUDGET: Duration = Duration::from_millis(150);

/// Times the first tier on `input` 7 times, after one cold call that is not counted (the
/// decoder helper stays warm between copies), checking each result changed. Prints the median,
/// the slowest and the cold time under `label`, with `sizes`, and returns the median.
fn median_first_tier(label: &str, sizes: &str, input: &[u8]) -> Duration {
    median_first_tier_with(label, sizes, input, false)
}

/// [`median_first_tier`], with Pure-Rust PNG compression on when `pure_rust_png` (#183).
fn median_first_tier_with(label: &str, sizes: &str, input: &[u8], pure_rust_png: bool) -> Duration {
    let cold = Instant::now();
    optimize_fast(input.to_vec(), Default::default(), pure_rust_png).unwrap();
    let cold = cold.elapsed();
    let mut times: Vec<Duration> = (0..7)
        .map(|_| {
            let start = Instant::now();
            let result = optimize_fast(input.to_vec(), Default::default(), pure_rust_png).unwrap();
            assert!(result.report.changed);
            start.elapsed()
        })
        .collect();
    times.sort();
    let median = times[times.len() / 2];
    println!(
        "first tier, {label}: {sizes}; median {median:?}, max {:?}, cold {cold:?}",
        times[times.len() - 1],
    );
    median
}

#[test]
#[ignore = "benchmark; run in release mode with --ignored --nocapture"]
fn first_tier_is_within_150_ms_on_the_screenshot() {
    let input = fixture("screenshot.png");
    let output = optimize_fast(input.clone(), Default::default(), false)
        .unwrap()
        .report
        .output_size;
    let sizes = format!("{} KB -> {} KB", input.len() / 1000, output / 1000);

    let median = median_first_tier("screenshot.png", &sizes, &input);

    assert!(median <= FIRST_RESULT_BUDGET, "first tier took {median:?}");
}

/// The first tier with Pure-Rust PNG compression on (#183) is within the same 150 ms.
#[test]
#[ignore = "benchmark; run in release mode with --ignored --nocapture"]
fn first_tier_with_pure_rust_png_is_within_150_ms_on_the_screenshot() {
    let input = fixture("screenshot.png");
    let sizes = format!("{} KB", input.len() / 1000);

    let median = median_first_tier_with("screenshot.png, zenflate", &sizes, &input, true);

    assert!(median <= FIRST_RESULT_BUDGET, "first tier took {median:?}");
}

/// #183's bar: with Pure-Rust PNG compression on, the final search of the screenshot takes at
/// most 15% longer than with C libdeflate, at each preset, with no budget so both do the same
/// work. Each back end runs 5 times, taking turns, after one cold run each; the medians count.
#[test]
#[ignore = "benchmark; run in release mode with --ignored --nocapture"]
fn final_search_with_pure_rust_png_is_at_most_15_percent_slower() {
    let input = fixture("screenshot.png");
    println!("| Preset | libdeflate | zenflate | zenflate / libdeflate |");
    println!("|---|---:|---:|---:|");
    let mut slowest = 0.0_f64;
    for quality in [Quality::Lossless, Quality::Balanced, Quality::Smallest] {
        let run = |pure_rust_png| {
            let options = OptimizeOptions {
                quality,
                pure_rust_png,
                ..OptimizeOptions::default()
            };
            let start = Instant::now();
            optimize(input.clone(), options).unwrap();
            start.elapsed()
        };
        run(false);
        run(true);
        let (mut libdeflate, mut zenflate) = (Vec::new(), Vec::new());
        for _ in 0..5 {
            libdeflate.push(run(false));
            zenflate.push(run(true));
        }
        libdeflate.sort();
        zenflate.sort();
        let (libdeflate, zenflate) = (libdeflate[2], zenflate[2]);
        let ratio = zenflate.as_secs_f64() / libdeflate.as_secs_f64();
        slowest = slowest.max(ratio);
        println!(
            "| {quality:?} | {} ms | {} ms | {ratio:.3} |",
            libdeflate.as_millis(),
            zenflate.as_millis()
        );
    }
    assert!(slowest <= 1.15, "zenflate took {slowest:.3} times as long");
}

/// ADR-0002: a JPEG gets a first tier only to remove metadata, within the same 150 ms. The
/// 12 MP photo with a phone's metadata, as the largest JPEG a Mac user copies often.
#[test]
#[ignore = "benchmark; run in release mode with --ignored --nocapture"]
fn first_tier_removes_a_large_jpegs_metadata_within_150_ms() {
    let input =
        common::jpeg_with_segments(&fixture("photo-12mp.jpg"), &common::camera_jpeg_segments());
    let sizes = format!("{} KB", input.len() / 1000);

    let median = median_first_tier("photo-12mp.jpg with metadata", &sizes, &input);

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
                    metadata: Default::default(),
                    shrink_hdr: true,
                    pure_rust_png: false,
                    own_png_quantizer: false,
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
                        metadata: Default::default(),
                        shrink_hdr: true,
                        pure_rust_png: false,
                        own_png_quantizer: false,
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
                        metadata: Default::default(),
                        shrink_hdr: true,
                        pure_rust_png: false,
                        own_png_quantizer: false,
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

/// The lossy PNG search on the fixture set (#5) and the realistic screenshots (#29): at the
/// Balanced and Smallest targets, the size and score of what the search writes, and the median
/// time of 3 runs. No time budget. Then the same for window screenshots with a transparent
/// shadow (see `common::window_with_shadow`). Compares quantizers (#31): run it on each and
/// compare sizes at the same target. Each row has the search with libimagequant, then with the
/// own quantizer (#184), each with quantette on opaque images.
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
    println!("| Fixture | Target | Output | Score | Time | Own quantizer: output | Score | Time |");
    println!("|---|---:|---:|---:|---:|---:|---:|---:|");
    for (file, input) in opaque.chain(transparent) {
        for target in [BALANCED_SCORE, SMALLEST_SCORE] {
            let mut cells = Vec::new();
            for own_png_quantizer in [false, true] {
                cells.push(search(&input, target, own_png_quantizer));
            }
            println!("| {file} | {target:.0} | {} |", cells.join(" | "));
        }
    }
}

/// The median of 3 lossy searches of `input` at `target`: output size, score and time cells.
fn search(input: &[u8], target: f64, own_png_quantizer: bool) -> String {
    let run = || {
        let start = Instant::now();
        let result = optimize(
            input.to_vec(),
            OptimizeOptions {
                quality: Quality::Target { score: target },
                time_budget_ms: None,
                metadata: Default::default(),
                shrink_hdr: true,
                pure_rust_png: false,
                own_png_quantizer,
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
    format!(
        "{:.1} KB{kind} | {:.1} | {} ms",
        result.bytes.len() as f64 / 1000.0,
        result.report.score,
        time.as_millis()
    )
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
                metadata: Default::default(),
                shrink_hdr: true,
                pure_rust_png: false,
                own_png_quantizer: false,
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

/// The 12 MP photo as an Ultra HDR file (#171), with a phone's metadata on the primary and a
/// gain map made from its highlights, a quarter of its size each way. The gain map is stored in
/// color, at the top of the encoder's range: three channels are the slowest case to re-encode.
fn hdr_photo_12mp() -> Vec<u8> {
    let photo = fixture("photo-12mp.jpg");
    let (width, height, gain) = common::gain_map_pixels(&decode_rgb(&photo));
    let rgba: Vec<u8> = gain.iter().flat_map(|&g| [g, g, g, 255]).collect();
    let png = common::encode_rgba(width as u32, height as u32, &rgba);
    let options = OptimizeOptions {
        quality: Quality::Lossless,
        time_budget_ms: None,
        metadata: Default::default(),
        shrink_hdr: true,
        pure_rust_png: false,
        own_png_quantizer: false,
    };
    let gain_map = convert(png, ImageFormat::Jpeg, options).unwrap();
    common::ultra_hdr(&photo, &common::camera_jpeg_segments(), &gain_map)
}

/// ADR-0002 and #171: the first tier of an HDR JPEG only blanks its metadata, within 150 ms.
#[test]
#[ignore = "benchmark; run in release mode with --ignored --nocapture"]
fn first_tier_blanks_an_hdr_jpegs_metadata_within_150_ms() {
    let input = hdr_photo_12mp();
    let sizes = format!("{} KB", input.len() / 1000);

    let median = median_first_tier("photo-12mp.jpg as Ultra HDR", &sizes, &input);

    assert!(median <= FIRST_RESULT_BUDGET, "first tier took {median:?}");
}

/// #171: the final tier of an HDR JPEG, against the same photo as a plain JPEG. The gain map's
/// encode and the container rebuild add at most 15% to the time of the primary's search. Prints
/// sizes, scores and the median time of 3 runs per preset. No time budget.
///
///     cargo test --release -p scrunch-engine --test benchmark hdr_jpeg -- --ignored --nocapture
#[test]
#[ignore = "benchmark; run in release mode with --ignored --nocapture"]
fn hdr_jpeg_final_tier_benchmark() {
    let sdr = fixture("photo-12mp.jpg");
    let hdr = hdr_photo_12mp();
    println!("| Input | Preset | Input size | Output | Score | Time |");
    println!("|---|---|---:|---:|---:|---:|");
    for quality in [Quality::Balanced, Quality::Smallest] {
        let options = OptimizeOptions {
            quality,
            time_budget_ms: None,
            metadata: Default::default(),
            shrink_hdr: true,
            pure_rust_png: false,
            own_png_quantizer: false,
        };
        let median = |name: &str, input: &[u8]| {
            let mut runs: Vec<_> = (0..3)
                .map(|_| {
                    let start = Instant::now();
                    let result = optimize(input.to_vec(), options.clone()).unwrap();
                    (start.elapsed(), result)
                })
                .collect();
            runs.sort_by_key(|(time, _)| *time);
            let (time, result) = runs.swap_remove(1);
            assert!(result.report.changed);
            println!(
                "| {name} | {quality:?} | {} KB | {} KB | {:.1} | {} ms |",
                input.len() / 1000,
                result.bytes.len() / 1000,
                result.report.score,
                time.as_millis()
            );
            time
        };
        let sdr_time = median("photo-12mp.jpg", &sdr);
        let hdr_time = median("as Ultra HDR", &hdr);

        assert!(
            hdr_time.as_secs_f64() <= sdr_time.as_secs_f64() * 1.15,
            "{quality:?}: HDR took {hdr_time:?}, SDR {sdr_time:?}"
        );
    }
}
