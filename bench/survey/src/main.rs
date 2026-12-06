//! The pure-Rust encoder survey (#179). Prints Markdown tables for the report in
//! `docs/benchmarks/2026-12-05-own-encoders-survey.md`.
//!
//!     cargo run --release -p scrunch-encoder-survey -- <table>
//!
//! `<table>` is png-quant, png-lossless, jpeg, webp-lossy, webp-lossless, probes or all.
//! Progress goes to stderr. `png-quant-own [filter]` prints the own quantizer's parity bar
//! (#184, `docs/benchmarks/2026-12-05-own-quantizer.md`), on the fixtures whose name contains
//! the filter, or all.
//!
//! Every encoder starts from the same decoded pixels and is scored with the engine's metric
//! (fast-ssim2) against them. See the report for the method.

mod common;
mod jpeg;
mod png_lossless;
mod png_quant;
mod webp;
mod zen;

use common::{
    Fixture, Image, Outcome, SCREENSHOTS, Scorer, TARGETS, change, decode, engine_convert,
    engine_convert_with, fixture, kb, median_time, quality_search, screenshot,
    screenshot_with_shadow, timed,
};
use scrunch_engine::{ImageFormat, Quality};

fn main() {
    let what = std::env::args().nth(1).unwrap_or_else(|| "all".into());
    println!(
        "machine: {}, {} threads; build: {}",
        cpu_name(),
        std::thread::available_parallelism().map_or(0, |n| n.get()),
        if cfg!(debug_assertions) {
            "debug"
        } else {
            "release"
        }
    );
    match what.as_str() {
        "png-quant" => png_quant_tables(),
        "png-quant-own" => png_quant_own_tables(std::env::args().nth(2)),
        "png-lossless" => png_lossless_table(),
        "jpeg" => jpeg_tables(),
        "webp-lossy" => webp_lossy_tables(),
        "webp-lossless" => webp_lossless_table(),
        "probes" => probes(),
        "all" => {
            png_quant_tables();
            png_lossless_table();
            jpeg_tables();
            webp_lossy_tables();
            webp_lossless_table();
        }
        other => {
            eprintln!(
                "unknown table {other}: png-quant, png-quant-own, png-lossless, jpeg, webp-lossy, webp-lossless \
                 or all"
            );
            std::process::exit(2);
        }
    }
}

fn cpu_name() -> String {
    std::fs::read_to_string("/proc/cpuinfo")
        .ok()
        .and_then(|s| {
            s.lines()
                .find(|l| l.starts_with("model name"))
                .and_then(|l| l.split(':').nth(1))
                .map(|s| s.trim().to_string())
        })
        .unwrap_or_else(|| std::env::consts::ARCH.into())
}

fn header(columns: &[&str]) {
    println!("| {} |", columns.join(" | "));
    println!(
        "|{}",
        columns
            .iter()
            .enumerate()
            .map(|(i, _)| if i < 2 { "---|" } else { "---:|" })
            .collect::<String>()
    );
}

/// Totals per column: bytes, and how many outputs missed the target or were not made.
#[derive(Default, Clone)]
struct Total {
    bytes: usize,
    misses: usize,
    missing: usize,
}

impl Total {
    fn add(&mut self, outcome: Option<&Outcome>) {
        match outcome {
            Some(o) => {
                self.bytes += o.bytes;
                self.misses += usize::from(!o.passed);
            }
            None => self.missing += 1,
        }
    }

    fn cell(&self, current: usize) -> String {
        if self.bytes == 0 && self.missing > 0 {
            return format!("not run ({})", self.missing);
        }
        let mut cell = format!("**{}** ({})", kb(self.bytes), change(self.bytes, current));
        if self.misses > 0 {
            cell += &format!(", {} lossless or missed", self.misses);
        }
        if self.missing > 0 {
            cell += &format!(", {} not run", self.missing);
        }
        cell
    }
}

fn png_quant_fixtures() -> Vec<(&'static str, Fixture)> {
    let mut list = Vec::new();
    for name in SCREENSHOTS {
        for scale in [1, 2] {
            list.push(("opaque screenshots", screenshot(name, scale)));
        }
    }
    for name in SCREENSHOTS {
        for scale in [1, 2] {
            list.push((
                "screenshots with shadow",
                screenshot_with_shadow(name, scale),
            ));
        }
    }
    list.push(("other", fixture("screenshot.png")));
    list.push(("other", fixture("photo.png")));
    list
}

fn png_quant_tables() {
    let quantizers = &png_quant::QUANTIZERS;
    let fixtures = png_quant_fixtures();
    for (preset, target) in TARGETS {
        println!("\n### PNG quantize, {preset} (target {target})\n");
        let mut columns = vec!["Fixture", "Lossless"];
        columns.extend(quantizers.iter().map(|q| q.name));
        header(&columns);
        let mut totals: Vec<(&str, Vec<Total>)> = Vec::new();
        for (group, f) in &fixtures {
            let png = f.image.to_png();
            let lossless = png_lossless::oxipng_libdeflate(&png).expect("oxipng").bytes;
            let scorer = Scorer::new(&f.image);
            let outcomes: Vec<Option<Outcome>> = quantizers
                .iter()
                .map(|q| png_quant::search(f, &scorer, target, q, lossless))
                .collect();
            let current = outcomes[0].as_ref().map_or(lossless, |o| o.bytes);
            let cells: Vec<String> = outcomes
                .iter()
                .map(|o| match o {
                    Some(o) => format!("{} ({})", o.cell(), change(o.bytes, current)),
                    None => "no alpha".into(),
                })
                .collect();
            println!("| {} | {} | {} |", f.name, kb(lossless), cells.join(" | "));
            if !totals.iter().any(|(g, _)| g == group) {
                totals.push((group, vec![Total::default(); quantizers.len()]));
            }
            let row = &mut totals.iter_mut().find(|(g, _)| g == group).unwrap().1;
            for (total, outcome) in row.iter_mut().zip(&outcomes) {
                total.add(outcome.as_ref());
            }
        }
        for (group, row) in totals {
            let current = row[0].bytes;
            let cells: Vec<String> = row.iter().map(|t| t.cell(current)).collect();
            println!("| **{group}** | | {} |", cells.join(" | "));
        }
    }
}

/// One fixture group's totals in [`png_quant_own_tables`].
#[derive(Default)]
struct OwnGroup {
    name: &'static str,
    /// libimagequant, own, today's keep-the-smaller and own-or-quantette bytes.
    bytes: [usize; 4],
    /// libimagequant's and the own quantizer's search times.
    search: [std::time::Duration; 2],
    /// Fixtures where the own quantizer is more than 10% larger than libimagequant.
    over: usize,
    /// Fixtures where the own quantizer found no palette.
    missed: usize,
}

/// The own quantizer's parity bar (#184): libimagequant, the own quantizer and quantette through
/// the palette search, and on opaque images the smaller of each with quantette, as the engine
/// keeps. Per group: total size, fixtures more than 10% larger than libimagequant, and the
/// search time against libimagequant's. `only` keeps the fixtures whose name contains it.
fn png_quant_own_tables(only: Option<String>) {
    let q = &png_quant::QUANTIZERS;
    let (lib, own, quantette) = (&q[0], &q[png_quant::OWN], &q[png_quant::QUANTETTE]);
    let fixtures: Vec<_> = png_quant_fixtures()
        .into_iter()
        .filter(|(_, f)| only.as_deref().is_none_or(|o| f.name.contains(o)))
        .collect();
    for (preset, target) in TARGETS {
        println!("\n### Own quantizer, {preset} (target {target})\n");
        header(&[
            "Fixture",
            "libimagequant (current)",
            "own quantizer",
            "quantette (opaque only)",
            "libimagequant or quantette (today)",
            "own or quantette",
        ]);
        let mut groups: Vec<OwnGroup> = Vec::new();
        for (group, f) in &fixtures {
            let png = f.image.to_png();
            let lossless = png_lossless::oxipng_libdeflate(&png).expect("oxipng").bytes;
            let scorer = Scorer::new(&f.image);
            let run = |q| png_quant::search(f, &scorer, target, q, lossless);
            let (l, o, k) = (run(lib).unwrap(), run(own).unwrap(), run(quantette));
            let smaller = |a: &Outcome| k.as_ref().map_or(a.bytes, |k| a.bytes.min(k.bytes));
            let (today, mine) = (smaller(&l), smaller(&o));
            println!(
                "| {} | {} | {} ({}) | {} | {} | {} ({}) |",
                f.name,
                l.cell(),
                o.cell(),
                change(o.bytes, l.bytes),
                k.as_ref().map_or("no alpha".into(), |k| k.cell()),
                kb(today),
                kb(mine),
                change(mine, today)
            );
            if !groups.iter().any(|g| g.name == *group) {
                groups.push(OwnGroup {
                    name: group,
                    ..OwnGroup::default()
                });
            }
            let g = groups.iter_mut().find(|g| g.name == *group).unwrap();
            for (t, b) in g.bytes.iter_mut().zip([l.bytes, o.bytes, today, mine]) {
                *t += b;
            }
            g.search[0] += l.search;
            g.search[1] += o.search;
            g.over += usize::from(o.bytes * 10 > l.bytes * 11);
            g.missed += usize::from(!o.passed);
        }
        for OwnGroup {
            name: group,
            bytes: b,
            search: t,
            over,
            missed,
        } in groups
        {
            println!(
                "| **{group}** | **{}** | **{}** ({}), {over} over 10%, {missed} lossless or \
                 missed | | **{}** | **{}** ({}) |",
                kb(b[0]),
                kb(b[1]),
                change(b[1], b[0]),
                kb(b[2]),
                kb(b[3]),
                change(b[3], b[2]),
            );
            println!(
                "| {group}: search time | {} ms | {} ms ({:.2} times) | | | |",
                t[0].as_millis(),
                t[1].as_millis(),
                t[1].as_secs_f64() / t[0].as_secs_f64()
            );
        }
    }
}

fn png_lossless_table() {
    let mut fixtures: Vec<Fixture> = SCREENSHOTS.iter().map(|n| screenshot(n, 2)).collect();
    fixtures.extend(SCREENSHOTS.iter().map(|n| screenshot_with_shadow(n, 2)));
    for name in ["screenshot.png", "mixed/card-over-photo.png", "photo.png"] {
        fixtures.push(fixture(name));
    }
    println!("\n### PNG lossless\n");
    println!(
        "Deflate times are the image data alone (median of 3); oxipng and png crate times are \
         the whole encode.\n"
    );
    header(&[
        "Fixture",
        "oxipng + libdeflate 11 (current)",
        "libdeflate 11, deflate only",
        "zenflate libdeflate(11)",
        "zenflate effort 30",
        "miniz_oxide 10",
        "oxipng + zopfli (5 it.)",
        "png crate",
    ]);
    let mut totals = vec![Total::default(); 7];
    for f in &fixtures {
        let png = f.image.to_png();
        let (current, time) = timed(|| png_lossless::current(&png));
        let current = current.expect("oxipng");
        let base = current.png.len();
        let deflate = |run: &dyn Fn(&[u8]) -> Option<Vec<u8>>| {
            let zlib = run(&current.raw).expect("deflates");
            let t = median_time(3, || {
                run(&current.raw);
            });
            (zlib, t)
        };
        let (c_zlib, c_time) = deflate(&|raw| png_lossless::libdeflate(raw, 11));
        let (z_zlib, z_time) = deflate(&|raw| png_lossless::zenflate_libdeflate(raw, 11));
        let (z30, z30_time) = deflate(&png_lossless::zenflate_max);
        let (mz, mz_time) = deflate(&png_lossless::miniz_max);
        let zopfli = png_lossless::oxipng_zopfli(&png).expect("zopfli");
        let png_crate = png_lossless::png_crate(&f.image).expect("png crate");
        let identical = if z_zlib == c_zlib {
            "identical"
        } else {
            "differs"
        };
        let sized =
            |bytes: usize, ms: u128| format!("{}, {ms} ms ({})", kb(bytes), change(bytes, base));
        let cells = [
            sized(base, time.as_millis()),
            sized(
                png_lossless::size_with(&current, &c_zlib),
                c_time.as_millis(),
            ),
            format!(
                "{}, {identical}",
                sized(
                    png_lossless::size_with(&current, &z_zlib),
                    z_time.as_millis()
                )
            ),
            sized(
                png_lossless::size_with(&current, &z30),
                z30_time.as_millis(),
            ),
            sized(png_lossless::size_with(&current, &mz), mz_time.as_millis()),
            sized(zopfli.bytes, zopfli.time.as_millis()),
            sized(png_crate.bytes, png_crate.time.as_millis()),
        ];
        let sizes = [
            base,
            png_lossless::size_with(&current, &c_zlib),
            png_lossless::size_with(&current, &z_zlib),
            png_lossless::size_with(&current, &z30),
            png_lossless::size_with(&current, &mz),
            zopfli.bytes,
            png_crate.bytes,
        ];
        for (total, bytes) in totals.iter_mut().zip(sizes) {
            total.bytes += bytes;
        }
        println!("| {} | {} |", f.name, cells.join(" | "));
    }
    let current = totals[0].bytes;
    let cells: Vec<String> = totals.iter().map(|t| t.cell(current)).collect();
    println!("| **All** | {} |", cells.join(" | "));
}

const JPEG_FIXTURES: [&str; 7] = [
    "photo.png",
    "photo-12mp.jpg",
    "photos/sky.jpg",
    "photos/beach.jpg",
    "mixed/card-over-photo.png",
    "screenshots/code@2x.png",
    "screenshots/article@2x.png",
];

fn jpeg_tables() {
    let fixtures: Vec<Fixture> = JPEG_FIXTURES.iter().map(|n| fixture(n)).collect();
    for (preset, target) in TARGETS {
        println!("\n### JPEG, {preset} (target {target})\n");
        let mut columns = vec!["Fixture", "jpegli (current)", "zenjpeg (engine setting)"];
        columns.extend(jpeg::ENCODERS.iter().map(|e| e.name));
        header(&columns);
        let mut totals = vec![Total::default(); 2 + jpeg::ENCODERS.len()];
        for f in &fixtures {
            let scorer = Scorer::new(&f.image);
            let current = engine_convert(
                &f.image,
                &scorer,
                ImageFormat::Jpeg,
                Quality::Target { score: target },
            );
            // The engine with its "Pure-Rust JPEG encoder" setting on (#186).
            let setting = engine_convert_with(
                &f.image,
                &scorer,
                ImageFormat::Jpeg,
                Quality::Target { score: target },
                true,
            );
            let mut outcomes = vec![current, setting];
            for encoder in &jpeg::ENCODERS {
                // Each candidate at 4:2:0 and 4:4:4; the smaller passing output counts.
                let best = [true, false]
                    .into_iter()
                    .filter_map(|sub| {
                        quality_search(&scorer, target, |q| (encoder.run)(&f.image, q, sub)).map(
                            |mut o| {
                                o.setting += if sub { " 4:2:0" } else { " 4:4:4" };
                                o
                            },
                        )
                    })
                    .min_by_key(|o| (!o.passed, o.bytes));
                outcomes.push(best);
            }
            print_row(&f.name, &outcomes, &mut totals);
        }
        print_totals(&totals);
    }

    println!("\n### JPEG, one encode at quality 95 (median of 3)\n");
    let mut columns = vec!["Fixture", "jpegli (current)", "zenjpeg (engine setting)"];
    let names: Vec<String> = jpeg::ENCODERS
        .iter()
        .flat_map(|e| [format!("{} 4:2:0", e.name), format!("{} 4:4:4", e.name)])
        .collect();
    columns.extend(names.iter().map(String::as_str));
    header(&columns);
    for name in ["photo.png", "photo-12mp.jpg", "screenshots/code@2x.png"] {
        let f = fixture(name);
        let png = f.image.to_png();
        let options = scrunch_engine::OptimizeOptions {
            quality: Quality::Lossless,
            time_budget_ms: None,
            metadata: Default::default(),
            shrink_hdr: true,
            pure_rust_png: false,
            own_png_quantizer: false,
            pure_rust_webp: false,
            pure_rust_jpeg: false,
        };
        // At Lossless, convert writes one JPEG at the top of its range (95).
        let current = median_time(3, || {
            scrunch_engine::convert(png.clone(), ImageFormat::Jpeg, options.clone()).unwrap();
        });
        let setting_options = scrunch_engine::OptimizeOptions {
            pure_rust_jpeg: true,
            ..options.clone()
        };
        let setting = median_time(3, || {
            scrunch_engine::convert(png.clone(), ImageFormat::Jpeg, setting_options.clone())
                .unwrap();
        });
        let mut cells = vec![
            format!("{} ms", current.as_millis()),
            format!("{} ms", setting.as_millis()),
        ];
        for encoder in &jpeg::ENCODERS {
            for sub in [true, false] {
                let t = median_time(3, || {
                    (encoder.run)(&f.image, 95, sub).expect("encodes");
                });
                cells.push(format!("{} ms", t.as_millis()));
            }
        }
        println!("| {} | {} |", f.name, cells.join(" | "));
    }
}

fn print_row(name: &str, outcomes: &[Option<Outcome>], totals: &mut [Total]) {
    let current = outcomes[0].as_ref().map_or(0, |o| o.bytes);
    let cells: Vec<String> = outcomes
        .iter()
        .zip(totals.iter_mut())
        .map(|(o, total)| {
            total.add(o.as_ref());
            match o {
                Some(o) => format!("{} ({})", o.cell(), change(o.bytes, current)),
                None => "failed".into(),
            }
        })
        .collect();
    println!("| {name} | {} |", cells.join(" | "));
}

fn print_totals(totals: &[Total]) {
    let current = totals[0].bytes;
    let cells: Vec<String> = totals.iter().map(|t| t.cell(current)).collect();
    println!("| **All** | {} |", cells.join(" | "));
}

fn webp_lossy_tables() {
    let photos: Vec<Fixture> = [
        "photo.png",
        "photo-12mp.jpg",
        "photos/sky.jpg",
        "photos/beach.jpg",
        "mixed/card-over-photo.png",
    ]
    .iter()
    .map(|n| fixture(n))
    .collect();
    for (preset, target) in TARGETS {
        println!("\n### WebP lossy, {preset} (target {target})\n");
        let mut columns = vec!["Fixture"];
        columns.extend(webp::LOSSY.iter().map(|e| e.name));
        header(&columns);
        let mut totals = vec![Total::default(); webp::LOSSY.len()];
        for f in &photos {
            let scorer = Scorer::new(&f.image);
            let outcomes: Vec<Option<Outcome>> = webp::LOSSY
                .iter()
                .map(|e| quality_search(&scorer, target, |q| (e.run)(&f.image, q)))
                .collect();
            print_row(&f.name, &outcomes, &mut totals);
        }
        print_totals(&totals);
    }
}

/// Follow-up checks on the WebP results: zenwebp's speed against size at each method, and
/// webp-rust's lossy output read by a second decoder.
fn probes() {
    println!("\n### zenwebp lossy at libwebp's method (2), Balanced (target 80)\n");
    header(&[
        "Fixture",
        "libwebp m2 (current)",
        "zenwebp m2",
        "zenwebp m4",
    ]);
    for name in ["photo.png", "photo-12mp.jpg", "photos/sky.jpg"] {
        let f = fixture(name);
        let scorer = Scorer::new(&f.image);
        let target = scrunch_engine::BALANCED_SCORE;
        let cells: Vec<String> = [
            &webp::LOSSY[0].run as &dyn Fn(&Image, u8) -> Option<Vec<u8>>,
            &|image: &Image, q| zen::zenwebp_lossy(image, q, 2),
            &|image: &Image, q| zen::zenwebp_lossy(image, q, 4),
        ]
        .iter()
        .map(|run| {
            let o = quality_search(&scorer, target, |q| run(&f.image, q)).expect("encodes");
            let q: u8 = o.setting[1..].parse().expect("quality");
            let t = median_time(3, || {
                run(&f.image, q);
            });
            format!("{}, encode {} ms", o.cell(), t.as_millis())
        })
        .collect();
        println!("| {} | {} |", f.name, cells.join(" | "));
    }

    println!("\n### zenwebp lossless by method (one encode, median of 3)\n");
    header(&[
        "Fixture",
        "libwebp level 6 (current)",
        "m0",
        "m2",
        "m4",
        "m6",
    ]);
    let mut list: Vec<Fixture> = ["code", "article"]
        .iter()
        .map(|n| screenshot(n, 2))
        .collect();
    list.push(screenshot_with_shadow("settings", 2));
    list.push(fixture("screenshot.png"));
    for f in &list {
        let current = (webp::LOSSLESS[0].run)(&f.image).expect("encodes").len();
        let t = median_time(3, || {
            (webp::LOSSLESS[0].run)(&f.image);
        });
        let mut cells = vec![format!("{}, {} ms", kb(current), t.as_millis())];
        for method in [0, 2, 4, 6] {
            let out = zen::zenwebp_lossless(&f.image, method).expect("encodes");
            let t = median_time(3, || {
                zen::zenwebp_lossless(&f.image, method);
            });
            cells.push(format!(
                "{}, {} ms ({})",
                kb(out.len()),
                t.as_millis(),
                change(out.len(), current)
            ));
        }
        println!("| {} | {} |", f.name, cells.join(" | "));
    }

    println!("\n### webp-rust lossy, q95, read by two decoders\n");
    header(&["Fixture", "image-webp", "webpkit"]);
    for name in ["photo.png", "photos/beach.jpg", "mixed/card-over-photo.png"] {
        let f = fixture(name);
        let scorer = Scorer::new(&f.image);
        let out = (webp::LOSSY[3].run)(&f.image, 95).expect("encodes");
        let ours = decode(&out).map(|d| scorer.score(&d.rgba));
        let theirs = webpkit::decode_rgba(&out)
            .ok()
            .map(|(_, rgba)| scorer.score(&rgba));
        let show = |s: Option<f64>| s.map_or("does not decode".into(), |s| format!("{s:.1}"));
        println!("| {} | {} | {} |", f.name, show(ours), show(theirs));
    }
}

fn webp_lossless_table() {
    println!("\n### WebP lossless (one encode, median of 3)\n");
    let mut graphics: Vec<Fixture> = SCREENSHOTS.iter().map(|n| screenshot(n, 2)).collect();
    graphics.extend(SCREENSHOTS.iter().map(|n| screenshot_with_shadow(n, 2)));
    graphics.push(fixture("screenshot.png"));
    graphics.push(fixture("mixed/card-over-photo.png"));
    let mut columns = vec!["Fixture"];
    columns.extend(webp::LOSSLESS.iter().map(|e| e.name));
    header(&columns);
    let mut totals = vec![Total::default(); webp::LOSSLESS.len()];
    for f in &graphics {
        let mut current = 0;
        let cells: Vec<String> = webp::LOSSLESS
            .iter()
            .zip(&mut totals)
            .map(|(e, total)| {
                eprintln!("{}: {}", f.name, e.name);
                let (out, _) = timed(|| (e.run)(&f.image));
                let Some(out) = out else {
                    total.missing += 1;
                    return "failed".into();
                };
                let time = median_time(3, || {
                    (e.run)(&f.image);
                });
                if current == 0 {
                    current = out.len();
                }
                let exact = decode(&out).is_some_and(|d| same_pixels(&d, &f.image));
                total.bytes += out.len();
                total.misses += usize::from(!exact);
                format!(
                    "{}, {} ms{} ({})",
                    kb(out.len()),
                    time.as_millis(),
                    if exact { "" } else { ", not exact" },
                    change(out.len(), current)
                )
            })
            .collect();
        println!("| {} | {} |", f.name, cells.join(" | "));
    }
    print_totals(&totals);
}

/// The same visible pixels: equal RGBA where alpha is not 0, and alpha 0 where it is.
fn same_pixels(a: &Image, b: &Image) -> bool {
    a.width == b.width
        && a.height == b.height
        && a.rgba
            .as_chunks::<4>()
            .0
            .iter()
            .zip(b.rgba.as_chunks::<4>().0.iter())
            .all(|(p, q)| p[3] == q[3] && (p[3] == 0 || p == q))
}

#[cfg(test)]
mod tests {
    //! Smoke tests: every encoder and quantizer in the survey runs on a small image, its output
    //! decodes, and the searches return an output that meets a low target.
    use super::*;

    /// A 96 × 64 image with a gradient, flat areas and sharp edges; with or without alpha.
    fn small(alpha: bool) -> Image {
        let (width, height) = (96u32, 64u32);
        let mut rgba = Vec::new();
        for y in 0..height {
            for x in 0..width {
                let edge = (x / 8 + y / 8) % 2 == 0;
                let r = (x * 255 / width) as u8;
                let g = if edge { 200 } else { 40 };
                let b = (y * 255 / height) as u8;
                let a = if alpha {
                    ((x + y) * 2).min(255) as u8
                } else {
                    255
                };
                rgba.extend([r, g, b, a]);
            }
        }
        Image {
            width,
            height,
            rgba,
        }
    }

    fn fixture_of(image: Image) -> Fixture {
        Fixture {
            name: "small".into(),
            image,
        }
    }

    #[test]
    fn every_quantizer_meets_a_low_target_through_the_palette_search() {
        for alpha in [false, true] {
            let f = fixture_of(small(alpha));
            let scorer = Scorer::new(&f.image);
            for q in &png_quant::QUANTIZERS {
                let outcome = png_quant::search(&f, &scorer, 30.0, q, usize::MAX);
                if !q.alpha && alpha {
                    assert!(outcome.is_none(), "{} has no alpha", q.name);
                    continue;
                }
                let outcome = outcome.unwrap_or_else(|| panic!("{} ran", q.name));
                assert!(outcome.passed, "{}: {outcome:?}", q.name);
                assert!(outcome.score >= 30.0);
            }
        }
    }

    #[test]
    fn every_lossless_png_encoder_writes_a_png_of_the_same_pixels() {
        let image = small(true);
        let png = image.to_png();
        assert!(png_lossless::oxipng_libdeflate(&png).is_some());
        assert!(png_lossless::oxipng_zopfli(&png).is_some());
        assert!(png_lossless::png_crate(&image).is_some());
        let current = png_lossless::current(&png).expect("oxipng");
        assert_eq!(
            png_lossless::zenflate_libdeflate(&current.raw, 11),
            png_lossless::libdeflate(&current.raw, 11),
            "zenflate's libdeflate mode is byte-identical"
        );
        for deflate in [png_lossless::zenflate_max, png_lossless::miniz_max] {
            let out = png_lossless::recompress_only(&png, deflate).expect("recompresses");
            let decoded = decode(&out).expect("decodes");
            assert_eq!(decoded.rgba, image.rgba);
        }
    }

    #[test]
    fn every_jpeg_encoder_meets_a_low_target_through_the_quality_search() {
        let image = small(false);
        let scorer = Scorer::new(&image);
        for encoder in &jpeg::ENCODERS {
            for sub in [true, false] {
                let outcome = quality_search(&scorer, 30.0, |q| (encoder.run)(&image, q, sub))
                    .unwrap_or_else(|| panic!("{} ran", encoder.name));
                assert!(outcome.passed, "{}: {outcome:?}", encoder.name);
            }
        }
    }

    #[test]
    fn every_lossy_webp_encoder_meets_a_low_target_through_the_quality_search() {
        let image = small(false);
        let scorer = Scorer::new(&image);
        for encoder in &webp::LOSSY {
            let outcome = quality_search(&scorer, 30.0, |q| (encoder.run)(&image, q))
                .unwrap_or_else(|| panic!("{} ran", encoder.name));
            assert!(outcome.passed, "{}: {outcome:?}", encoder.name);
        }
    }

    #[test]
    fn every_lossless_webp_encoder_decodes() {
        let image = small(true);
        for encoder in &webp::LOSSLESS {
            let out = (encoder.run)(&image).unwrap_or_else(|| panic!("{} ran", encoder.name));
            assert!(decode(&out).is_some(), "{} decodes", encoder.name);
        }
    }

    #[test]
    fn the_engine_converts_to_jpeg_at_the_target() {
        let image = small(false);
        let scorer = Scorer::new(&image);
        let outcome = engine_convert(
            &image,
            &scorer,
            ImageFormat::Jpeg,
            Quality::Target { score: 50.0 },
        )
        .expect("converts");
        assert!(outcome.passed, "{outcome:?}");
    }
}
