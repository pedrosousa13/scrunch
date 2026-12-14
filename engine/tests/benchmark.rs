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
                    pure_rust_webp: false,
                    pure_rust_jpeg: false,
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
                        pure_rust_webp: false,
                        pure_rust_jpeg: false,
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
                        pure_rust_webp: false,
                        pure_rust_jpeg: false,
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
                pure_rust_webp: false,
                pure_rust_jpeg: false,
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
                pure_rust_webp: false,
                pure_rust_jpeg: false,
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

/// The 12 MP photo's gain map (#171), as a JPEG: made from its highlights, a quarter of its size
/// each way. Stored in color, at the top of the encoder's range: three channels are the slowest
/// case to re-encode.
fn gain_map_12mp(photo: &[u8]) -> Vec<u8> {
    let (width, height, gain) = common::gain_map_pixels(&decode_rgb(photo));
    let rgba: Vec<u8> = gain.iter().flat_map(|&g| [g, g, g, 255]).collect();
    let png = common::encode_rgba(width as u32, height as u32, &rgba);
    let options = OptimizeOptions {
        quality: Quality::Lossless,
        time_budget_ms: None,
        metadata: Default::default(),
        shrink_hdr: true,
        pure_rust_png: false,
        own_png_quantizer: false,
        pure_rust_webp: false,
        pure_rust_jpeg: false,
    };
    convert(png, ImageFormat::Jpeg, options).unwrap()
}

/// The 12 MP photo as an Ultra HDR file (#171), with a phone's metadata on the primary and the
/// gain map of [`gain_map_12mp`].
fn hdr_photo_12mp() -> Vec<u8> {
    let photo = fixture("photo-12mp.jpg");
    common::ultra_hdr(
        &photo,
        &common::camera_jpeg_segments(),
        &gain_map_12mp(&photo),
    )
}

/// The 12 MP photo in each gain map layout of #171, with a phone's metadata on the primary and
/// the same gain map: Ultra HDR; ISO 21496-1 (the version on the primary, the parameters on the
/// gain map); Apple (XMP in Apple's namespace on the gain map; the headroom would be in the
/// primary's EXIF maker note, which only metadata removal looks at).
fn hdr_photos_12mp() -> [(&'static str, Vec<u8>); 3] {
    let photo = fixture("photo-12mp.jpg");
    let gain_map = gain_map_12mp(&photo);
    let camera = common::camera_jpeg_segments();
    let iso_version = common::jpeg_segment(0xE2, common::ISO_GAIN_MAP);
    let iso_parameters = [common::ISO_GAIN_MAP, b"gain map parameters"].concat();
    let iso_gain_map =
        common::jpeg_with_segments(&gain_map, &[common::jpeg_segment(0xE2, &iso_parameters)]);
    let apple_xmp = br#"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description xmlns:HDRGainMap="http://ns.apple.com/HDRGainMap/1.0/" HDRGainMap:HDRGainMapVersion="65536"/></rdf:RDF></x:xmpmeta>"#;
    let apple_xmp = [b"http://ns.adobe.com/xap/1.0/\0".as_slice(), apple_xmp].concat();
    let apple_gain_map =
        common::jpeg_with_segments(&gain_map, &[common::jpeg_segment(0xE1, &apple_xmp)]);
    [
        (
            "as Ultra HDR",
            common::ultra_hdr(&photo, &camera, &gain_map),
        ),
        (
            "as ISO 21496-1",
            common::with_mpf(
                &photo,
                &[camera.clone(), vec![iso_version]].concat(),
                &[&iso_gain_map],
            ),
        ),
        (
            "as Apple",
            common::with_mpf(&photo, &camera, &[&apple_gain_map]),
        ),
    ]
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

/// #171: the final tier of an HDR JPEG in each gain map layout ([`hdr_photos_12mp`]), against
/// the same photo as a plain JPEG. The gain map's encode and the container rebuild add at most
/// 15% to the time of the primary's search, with the "Pure-Rust JPEG encoder" setting off and on
/// (#186). Prints sizes, scores and the median time of 3 runs per preset. No time budget.
///
///     cargo test --release -p scrunch-engine --test benchmark hdr_jpeg -- --ignored --nocapture
#[test]
#[ignore = "benchmark; run in release mode with --ignored --nocapture"]
fn hdr_jpeg_final_tier_benchmark() {
    let sdr = fixture("photo-12mp.jpg");
    let hdr = hdr_photos_12mp();
    println!("| Input | Encoder | Preset | Input size | Output | Score | Time |");
    println!("|---|---|---|---:|---:|---:|---:|");
    let presets = [Quality::Balanced, Quality::Smallest];
    for (pure_rust_jpeg, quality) in [false, true]
        .into_iter()
        .flat_map(|p| presets.map(|q| (p, q)))
    {
        let encoder = if pure_rust_jpeg { "zenjpeg" } else { "jpegli" };
        let options = OptimizeOptions {
            quality,
            time_budget_ms: None,
            metadata: Default::default(),
            shrink_hdr: true,
            pure_rust_png: false,
            own_png_quantizer: false,
            pure_rust_webp: false,
            pure_rust_jpeg,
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
                "| {name} | {encoder} | {quality:?} | {} KB | {} KB | {:.1} | {} ms |",
                input.len() / 1000,
                result.bytes.len() / 1000,
                result.report.score,
                time.as_millis()
            );
            time
        };
        let sdr_time = median("photo-12mp.jpg", &sdr);
        for (name, input) in &hdr {
            let hdr_time = median(name, input);
            assert!(
                hdr_time.as_secs_f64() <= sdr_time.as_secs_f64() * 1.15,
                "{encoder} {quality:?} {name}: HDR took {hdr_time:?}, SDR {sdr_time:?}"
            );
        }
    }
}

/// Decodes a WebP to RGBA8 with image-webp, independently of the engine.
fn decode_webp_rgba(bytes: &[u8]) -> common::Rgba {
    let mut decoder = image_webp::WebPDecoder::new(std::io::Cursor::new(bytes)).unwrap();
    let (width, height) = decoder.dimensions();
    let mut buf = vec![0; decoder.output_buffer_size().unwrap()];
    decoder.read_image(&mut buf).unwrap();
    let pixels = if decoder.has_alpha() {
        buf
    } else {
        buf.chunks(3)
            .flat_map(|p| [p[0], p[1], p[2], 255])
            .collect()
    };
    common::Rgba {
        width: width as usize,
        height: height as usize,
        pixels,
    }
}

/// A PNG or JPEG as RGBA8, independently of the engine.
fn input_rgba(bytes: &[u8]) -> common::Rgba {
    if bytes.starts_with(b"\x89PNG") {
        return common::decode_rgba(bytes);
    }
    let rgb = decode_rgb(bytes);
    common::Rgba {
        width: rgb.width,
        height: rgb.height,
        pixels: rgb
            .pixels
            .chunks(3)
            .flat_map(|p| [p[0], p[1], p[2], 255])
            .collect(),
    }
}

/// The parity bar of the "Pure-Rust WebP encoder" setting (#185, from the #179 survey), lossy
/// part: on the 5 photos at Balanced and Smallest, `convert` to WebP with the setting off
/// (libwebp at method 2) and on (zenwebp). The conversion (decode, quality search, container)
/// takes at most 1.5 times as long, and the total size is at most 1.5% larger at Balanced and
/// 4.5% larger at Smallest. The survey bar was "no larger"; zenwebp at method 1 measured +0.9%
/// and +3.7%, and on 2026-12-05 the maintainer accepted that size for the speed
/// (docs/benchmarks/2026-12-05-pure-rust-webp.md). Scores are rust-av's SSIMULACRA2 on the
/// output decoded with image-webp. No time budget; one run each, the two encoders one after the
/// other per fixture.
///
///     cargo test --release -p scrunch-engine --test benchmark pure_rust_webp_lossy \
///       -- --ignored --nocapture
#[test]
#[ignore = "benchmark; run in release mode with --ignored --nocapture"]
fn pure_rust_webp_lossy_benchmark() {
    let photos = [
        "photo.png",
        "photo-12mp.jpg",
        "photos/sky.jpg",
        "photos/beach.jpg",
        "mixed/card-over-photo.png",
    ];
    let mut fails = Vec::new();
    for quality in [Quality::Balanced, Quality::Smallest] {
        println!("\n{quality:?}\n");
        println!("| Fixture | libwebp m2 (setting off) | zenwebp (setting on) |");
        println!("|---|---:|---:|");
        let mut totals = [(0usize, Duration::ZERO); 2];
        for name in photos {
            let input = fixture(name);
            let original = input_rgba(&input);
            let cells: Vec<String> = [false, true]
                .into_iter()
                .zip(&mut totals)
                .map(|(pure_rust_webp, total)| {
                    let options = OptimizeOptions {
                        quality,
                        time_budget_ms: None,
                        metadata: Default::default(),
                        shrink_hdr: true,
                        pure_rust_png: false,
                        own_png_quantizer: false,
                        pure_rust_webp,
                        pure_rust_jpeg: false,
                    };
                    let start = Instant::now();
                    let output = convert(input.clone(), ImageFormat::WebP, options).unwrap();
                    let time = start.elapsed();
                    let score = common::ssimulacra2_alpha(&original, &decode_webp_rgba(&output));
                    *total = (total.0 + output.len(), total.1 + time);
                    format!(
                        "{:.1} KB, {score:.1}, {} ms",
                        output.len() as f64 / 1000.0,
                        time.as_millis()
                    )
                })
                .collect();
            println!("| `{name}` | {} |", cells.join(" | "));
        }
        let [(lib_size, lib_time), (zen_size, zen_time)] = totals;
        let size = zen_size as f64 / lib_size as f64 - 1.0;
        let time = zen_time.as_secs_f64() / lib_time.as_secs_f64();
        println!(
            "| **All** | **{:.1} KB, {} ms** | **{:.1} KB ({:+.1}%), {} ms ({time:.2}x)** |",
            lib_size as f64 / 1000.0,
            lib_time.as_millis(),
            zen_size as f64 / 1000.0,
            size * 100.0,
            zen_time.as_millis(),
        );
        let max_size = match quality {
            Quality::Smallest => 0.045,
            _ => 0.015,
        };
        if size > max_size || time > 1.5 {
            fails.push(format!(
                "{quality:?}: size {:+.1}%, time {time:.2}x",
                size * 100.0
            ));
        }
    }
    assert!(fails.is_empty(), "misses the accepted bar: {fails:?}");
}

/// libwebp lossless at level 6 with exact colors, as the engine encodes it.
fn libwebp_lossless(rgba: &[u8], width: u32, height: u32) -> Vec<u8> {
    use libwebp_sys as ffi;
    use std::ffi::c_int;
    // SAFETY: as in engine/src/webp.rs: every struct is initialized by its init function, the
    // picture copies the pixels, and the writer outlives WebPEncode.
    unsafe {
        let mut config = std::mem::zeroed::<ffi::WebPConfig>();
        let version = ffi::WEBP_ENCODER_ABI_VERSION as c_int;
        let preset = ffi::WebPPreset::WEBP_PRESET_DEFAULT;
        assert_ne!(
            ffi::WebPConfigInitInternal(&mut config, preset, 75.0, version),
            0
        );
        assert_ne!(ffi::WebPConfigLosslessPreset(&mut config, 6), 0);
        config.exact = 1;
        config.thread_level = 1;
        let mut picture = std::mem::zeroed::<ffi::WebPPicture>();
        assert_ne!(ffi::WebPPictureInitInternal(&mut picture, version), 0);
        picture.use_argb = 1;
        picture.width = width as c_int;
        picture.height = height as c_int;
        let mut writer = std::mem::zeroed::<ffi::WebPMemoryWriter>();
        ffi::WebPMemoryWriterInit(&mut writer);
        picture.writer = Some(ffi::WebPMemoryWrite);
        picture.custom_ptr = (&raw mut writer).cast();
        let stride = width as c_int * 4;
        assert_ne!(
            ffi::WebPPictureImportRGBA(&mut picture, rgba.as_ptr(), stride),
            0
        );
        assert_ne!(ffi::WebPEncode(&config, &mut picture), 0);
        let out = std::slice::from_raw_parts(writer.mem, writer.size).to_vec();
        ffi::WebPMemoryWriterClear(&mut writer);
        ffi::WebPPictureFree(&mut picture);
        out
    }
}

/// zenwebp lossless at `method` (0 to 6) and effort `quality` (0 to 100), exact colors.
fn zenwebp_lossless(rgba: &[u8], width: u32, height: u32, method: u8, quality: f32) -> Vec<u8> {
    let config = zenwebp::LosslessConfig::new()
        .with_method(method)
        .with_quality(quality)
        .with_exact(true);
    zenwebp::EncodeRequest::lossless(&config, rgba, zenwebp::PixelLayout::Rgba8, width, height)
        .encode()
        .unwrap()
}

/// The parity bar of the "Pure-Rust WebP encoder" setting (#185), lossless part: on the 12
/// lossless fixtures, libwebp level 6 against zenwebp at several methods and efforts (`m4 q75`
/// is method 4, effort 75). One encode, median of 3. The bar: total size no larger than
/// libwebp's and each encode at most 2 times libwebp's time. Prints, per setting, whether it
/// meets the bar; the engine keeps libwebp for lossless when none does. GRID overrides the
/// settings, as `m:q` pairs (`4:75,6:100`).
///
///     cargo test --release -p scrunch-engine --test benchmark pure_rust_webp_lossless \
///       -- --ignored --nocapture
#[test]
#[ignore = "benchmark; run in release mode with --ignored --nocapture"]
fn pure_rust_webp_lossless_benchmark() {
    let grid: Vec<(u8, f32)> = std::env::var("GRID")
        .unwrap_or_else(|_| "0:100,2:75,4:75,4:100,5:90,6:100".into())
        .split(',')
        .map(|pair| {
            let (m, q) = pair.split_once(':').unwrap();
            (m.parse().unwrap(), q.parse().unwrap())
        })
        .collect();
    let median = |encode: &dyn Fn() -> Vec<u8>| {
        let mut runs: Vec<_> = (0..3)
            .map(|_| {
                let start = Instant::now();
                let bytes = encode();
                (start.elapsed(), bytes.len())
            })
            .collect();
        runs.sort();
        runs[1]
    };
    let screenshots = SCREENSHOTS.map(|(name, _, _)| format!("screenshots/{name}@2x.png"));
    let mut fixtures: Vec<(String, Vec<u8>)> = screenshots
        .iter()
        .map(|name| (name.clone(), fixture(name)))
        .collect();
    for name in &screenshots {
        fixtures.push((format!("{name} + shadow"), window_with_shadow(name)));
    }
    for name in ["screenshot.png", "mixed/card-over-photo.png"] {
        fixtures.push((name.to_string(), fixture(name)));
    }
    let header: Vec<String> = grid.iter().map(|(m, q)| format!("m{m} q{q}")).collect();
    println!("| Fixture | libwebp level 6 | {} |", header.join(" | "));
    println!("|---|---:|{}", "---:|".repeat(grid.len()));
    let mut lib_total = 0;
    let mut totals = vec![(0usize, 0f64); grid.len()];
    for (name, png) in &fixtures {
        let image = common::decode_rgba(png);
        let (w, h) = (image.width as u32, image.height as u32);
        let (lib_time, lib_size) = median(&|| libwebp_lossless(&image.pixels, w, h));
        lib_total += lib_size;
        let mut row = format!(
            "| `{name}` | {:.1} KB, {} ms |",
            lib_size as f64 / 1000.0,
            lib_time.as_millis()
        );
        for (&(m, q), total) in grid.iter().zip(&mut totals) {
            let (time, size) = median(&|| zenwebp_lossless(&image.pixels, w, h, m, q));
            let ratio = time.as_secs_f64() / lib_time.as_secs_f64();
            *total = (total.0 + size, total.1.max(ratio));
            row += &format!(
                " {:.1} KB, {} ms ({:+.0}%, {ratio:.1}x) |",
                size as f64 / 1000.0,
                time.as_millis(),
                (size as f64 / lib_size as f64 - 1.0) * 100.0
            );
        }
        println!("{row}");
    }
    let mut row = format!("| **All** | **{:.1} KB** |", lib_total as f64 / 1000.0);
    for (size, worst) in &totals {
        let meets = *size <= lib_total && *worst <= 2.0;
        row += &format!(
            " **{:.1} KB ({:+.1}%), slowest {worst:.1}x: {}** |",
            *size as f64 / 1000.0,
            (*size as f64 / lib_total as f64 - 1.0) * 100.0,
            if meets { "meets the bar" } else { "misses" }
        );
    }
    println!("{row}");
}

/// The fixtures of the JPEG parity bar (#186): the 7 of the pure-Rust encoder survey (#179).
const JPEG_PARITY_FIXTURES: [&str; 7] = [
    "photo.png",
    "photo-12mp.jpg",
    "photos/sky.jpg",
    "photos/beach.jpg",
    "mixed/card-over-photo.png",
    "screenshots/code@2x.png",
    "screenshots/article@2x.png",
];

/// `convert` to JPEG with the "Pure-Rust JPEG encoder" setting as `pure_rust_jpeg` (#186).
fn convert_to_jpeg(png: &[u8], quality: Quality, pure_rust_jpeg: bool) -> Vec<u8> {
    let options = OptimizeOptions {
        quality,
        time_budget_ms: None,
        metadata: Default::default(),
        shrink_hdr: true,
        pure_rust_png: false,
        own_png_quantizer: false,
        pure_rust_webp: false,
        pure_rust_jpeg,
    };
    convert(png.to_vec(), ImageFormat::Jpeg, options).unwrap()
}

/// The parity bar of the "Pure-Rust JPEG encoder" setting (#186, from the #179 survey): on the
/// survey's 7 fixtures, each decoded to a PNG as the survey does, `convert` to JPEG with the
/// setting off (jpegli) and on (zenjpeg). At Balanced and Smallest the total size is within 1%
/// of jpegli's; one encode (`convert` at Lossless: one encode at quality 95, median of 3) takes
/// at most 1.5 times as long. Scores are rust-av's SSIMULACRA2 on the output decoded with
/// zune-jpeg. No time budget.
///
///     cargo test --release -p scrunch-engine --test benchmark pure_rust_jpeg \
///       -- --ignored --nocapture
#[test]
#[ignore = "benchmark; run in release mode with --ignored --nocapture"]
fn pure_rust_jpeg_benchmark() {
    let inputs: Vec<_> = JPEG_PARITY_FIXTURES
        .iter()
        .map(|name| {
            let rgb = decode_rgb(&fixture(name));
            let rgba: Vec<u8> = rgb
                .pixels
                .chunks(3)
                .flat_map(|p| [p[0], p[1], p[2], 255])
                .collect();
            let png = common::encode_rgba(rgb.width as u32, rgb.height as u32, &rgba);
            (*name, rgb, png)
        })
        .collect();
    let mut fails = Vec::new();
    for quality in [Quality::Balanced, Quality::Smallest] {
        println!("\n{quality:?}\n");
        println!("| Fixture | jpegli (setting off) | zenjpeg (setting on) |");
        println!("|---|---:|---:|");
        let mut totals = [(0usize, Duration::ZERO); 2];
        for (name, rgb, png) in &inputs {
            let cells: Vec<String> = [false, true]
                .into_iter()
                .zip(&mut totals)
                .map(|(pure_rust_jpeg, total)| {
                    let start = Instant::now();
                    let output = convert_to_jpeg(png, quality, pure_rust_jpeg);
                    let time = start.elapsed();
                    let score = ssimulacra2(rgb, &decode_rgb(&output));
                    *total = (total.0 + output.len(), total.1 + time);
                    format!(
                        "{:.1} KB, {score:.1}, {} ms",
                        output.len() as f64 / 1000.0,
                        time.as_millis()
                    )
                })
                .collect();
            println!("| `{name}` | {} |", cells.join(" | "));
        }
        let [(jpegli_size, jpegli_time), (zen_size, zen_time)] = totals;
        let size = zen_size as f64 / jpegli_size as f64 - 1.0;
        println!(
            "| **All** | **{:.1} KB, {} ms** | **{:.1} KB ({:+.1}%), {} ms ({:.2}x)** |",
            jpegli_size as f64 / 1000.0,
            jpegli_time.as_millis(),
            zen_size as f64 / 1000.0,
            size * 100.0,
            zen_time.as_millis(),
            zen_time.as_secs_f64() / jpegli_time.as_secs_f64(),
        );
        if size > 0.01 {
            fails.push(format!("{quality:?}: size {:+.1}%", size * 100.0));
        }
    }

    println!("\nOne encode at quality 95 (median of 3)\n");
    println!("| Fixture | jpegli | zenjpeg | Ratio |");
    println!("|---|---:|---:|---:|");
    for (name, _, png) in &inputs {
        let [jpegli, zen] = [false, true].map(|pure_rust_jpeg| {
            let mut times: Vec<_> = (0..3)
                .map(|_| {
                    let start = Instant::now();
                    convert_to_jpeg(png, Quality::Lossless, pure_rust_jpeg);
                    start.elapsed()
                })
                .collect();
            times.sort();
            times[1]
        });
        let ratio = zen.as_secs_f64() / jpegli.as_secs_f64();
        println!(
            "| `{name}` | {} ms | {} ms | {ratio:.2}x |",
            jpegli.as_millis(),
            zen.as_millis()
        );
        if ratio > 1.5 {
            fails.push(format!("{name}: one encode {ratio:.2}x"));
        }
    }
    assert!(fails.is_empty(), "misses the parity bar: {fails:?}");
}

/// Lossy GIFs (#252): input, lossless, Balanced and Smallest output sizes, Balanced's score and
/// time, on GIFs dithered into their palette and not. The ImageIO fixture is the app tests'
/// animated.gif (engine/tests/fixtures/make-gif.swift), which ImageIO dithers. Not a gate.
///
///     cargo test --release -p scrunch-engine --test benchmark gif_lossy -- --ignored --nocapture
#[test]
#[ignore = "benchmark; run in release mode with --ignored --nocapture"]
fn gif_lossy_benchmark() {
    let imageio = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../app/Tests/ScrunchCoreTests/Fixtures/animated.gif");
    let mut inputs = vec![(
        "ImageIO animated.gif, dithered".to_string(),
        std::fs::read(&imageio).unwrap(),
    )];
    for (width, height, frames) in [(48, 32, 6), (240, 160, 6), (480, 320, 12)] {
        for dither in [true, false] {
            let kind = if dither { "dithered" } else { "undithered" };
            inputs.push((
                format!("gradient {width}x{height}, {frames} frames, {kind}"),
                common::gradient_gif(width, height, frames, dither),
            ));
        }
    }
    println!("| GIF | Input | Lossless | Balanced | Smallest | Score | Time |");
    println!("|---|---:|---:|---:|---:|---:|---:|");
    for (name, input) in inputs {
        let run = |quality| {
            let start = Instant::now();
            let options = OptimizeOptions {
                quality,
                ..OptimizeOptions::default()
            };
            let result = optimize(input.clone(), options).unwrap();
            (result, start.elapsed())
        };
        let (lossless, _) = run(Quality::Lossless);
        let (balanced, time) = run(Quality::Balanced);
        let (smallest, _) = run(Quality::Smallest);
        println!(
            "| {name} | {} B | {} B | {} B | {} B | {:.1} | {} ms |",
            input.len(),
            lossless.bytes.len(),
            balanced.bytes.len(),
            smallest.bytes.len(),
            balanced.report.score,
            time.as_millis(),
        );
    }
}
