//! Throwaway: #57 distribution. Not committed.
mod common;
use std::time::Instant;
use common::fixture;
use scrunch_engine::{ImageFormat, OptimizeOptions, Quality, convert};

fn screenshot_6k() -> Vec<u8> {
    let small = common::decode_rgb(&fixture("screenshot.png"));
    let (width, height) = (small.width * 2, small.height * 2);
    let mut rgb = Vec::with_capacity(width * height * 3);
    for y in 0..height { for x in 0..width {
        let at = ((y / 2) * small.width + x / 2) * 3;
        rgb.extend_from_slice(&small.pixels[at..at + 3]);
    }}
    let mut png = Vec::new();
    let mut e = png::Encoder::new(&mut png, width as u32, height as u32);
    e.set_color(png::ColorType::Rgb);
    e.set_compression(png::Compression::Fast);
    e.write_header().unwrap().write_image_data(&rgb).unwrap();
    png
}

fn load() -> String { String::from_utf8(std::process::Command::new("sysctl").args(["-n","vm.loadavg"]).output().unwrap().stdout).unwrap().trim().to_string() }

#[test]
#[ignore]
fn measure57() {
    let reps: usize = std::env::var("REPS").ok().and_then(|s| s.parse().ok()).unwrap_or(20);
    let only = std::env::var("ONLY").ok();
    let inputs = [
        ("screenshot.png", fixture("screenshot.png")),
        ("photo.png", fixture("photo.png")),
        ("photo-12mp.jpg", fixture("photo-12mp.jpg")),
        ("6K screenshot", screenshot_6k()),
    ];
    let mut times: Vec<(String, Vec<u128>)> = Vec::new();
    for rep in 0..reps {
        eprintln!("rep {rep} load {}", load());
        let mut i = 0;
        for (name, input) in &inputs {
            if let Some(o) = &only { if !name.contains(o.as_str()) { continue; } }
            for format in [ImageFormat::WebP, ImageFormat::Avif] {
                for quality in [Quality::Lossless, Quality::Balanced, Quality::Smallest] {
                    eprintln!("D57 START {name} {format:?} {quality:?}"); let start = Instant::now();
                    convert(input.clone(), format, OptimizeOptions { quality, time_budget_ms: std::env::var("BUDGET").ok().map(|b| b.parse().unwrap()), metadata: Default::default() }).unwrap();
                    let ms = start.elapsed().as_millis();
                    if rep == 0 { times.push((format!("{name} {format:?} {quality:?}"), vec![])); }
                    times[i].1.push(ms);
                    i += 1;
                }
            }
        }
    }
    eprintln!("end load {}", load());
    println!("{:<40} {:>5} {:>5} {:>5} {:>5} {:>5}", "case", "min", "p50", "p90", "max", ">1.5s");
    for (name, mut t) in times {
        t.sort();
        let n = t.len();
        println!("{:<40} {:>5} {:>5} {:>5} {:>5} {:>5}", name, t[0], t[n/2], t[(n*9/10).min(n-1)], t[n-1], t.iter().filter(|&&x| x > 1500).count());
    }
}
