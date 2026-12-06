//! Fixtures, the metric, decoders and the quality search every format shares.

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use fast_ssim2::{PixelDescriptor, PixelSlice, Ssimulacra2Config, Ssimulacra2Reference};

/// The SSIMULACRA2 targets of the lossy presets, as in the engine.
pub const TARGETS: [(&str, f64); 2] = [
    ("Balanced", scrunch_engine::BALANCED_SCORE),
    ("Smallest", scrunch_engine::SMALLEST_SCORE),
];

/// The quality range the engine's JPEG and WebP searches use (`engine/src/jpeg.rs`,
/// `engine/src/webp.rs`). Every candidate is searched over the same range.
pub const QUALITIES: std::ops::RangeInclusive<u8> = 30..=95;

/// 8-bit RGBA pixels, rows with no padding.
#[derive(Clone)]
pub struct Image {
    pub width: u32,
    pub height: u32,
    pub rgba: Vec<u8>,
}

impl Image {
    pub fn opaque(&self) -> bool {
        self.rgba.as_chunks::<4>().0.iter().all(|p| p[3] == 255)
    }

    pub fn rgb(&self) -> Vec<u8> {
        self.rgba
            .as_chunks::<4>()
            .0
            .iter()
            .flat_map(|p| [p[0], p[1], p[2]])
            .collect()
    }

    /// A lossless PNG of the pixels, fast compression: the input the engine gets, so that every
    /// encoder starts from the same pixels.
    pub fn to_png(&self) -> Vec<u8> {
        let mut out = Vec::new();
        let mut encoder = png::Encoder::new(&mut out, self.width, self.height);
        encoder.set_color(png::ColorType::Rgba);
        encoder.set_depth(png::BitDepth::Eight);
        encoder.set_compression(png::Compression::Fast);
        let mut writer = encoder.write_header().expect("PNG header");
        writer.write_image_data(&self.rgba).expect("PNG data");
        writer.finish().expect("PNG end");
        out
    }
}

/// One input of the survey.
pub struct Fixture {
    pub name: String,
    pub image: Image,
}

pub fn fixtures_dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../engine/tests/fixtures")
}

/// Decodes a fixture file with the engine's decoder.
pub fn fixture(name: &str) -> Fixture {
    let path = fixtures_dir().join(name);
    let bytes = std::fs::read(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
    let decoded = scrunch_engine::decode(bytes).expect("fixture decodes");
    Fixture {
        name: format!("`{name}`"),
        image: Image {
            width: decoded.width,
            height: decoded.height,
            rgba: decoded.rgba,
        },
    }
}

/// The screenshot fixtures (#29), name and scale.
pub const SCREENSHOTS: [&str; 5] = ["settings", "code", "chart", "article", "dark"];

pub fn screenshot(name: &str, scale: u32) -> Fixture {
    fixture(&format!("screenshots/{name}@{scale}x.png"))
}

/// The screenshot as macOS saves a window: rounded, anti-aliased corners on a transparent
/// canvas, over a soft black drop shadow. The same drawing as `window_with_shadow` in
/// `engine/tests/common/mod.rs`, so that every alpha from 0 to 255 occurs.
pub fn screenshot_with_shadow(name: &str, scale: u32) -> Fixture {
    let window = screenshot(name, scale).image;
    let s = (window.width / 800).max(1) as f32;
    let (margin, radius, sigma) = (40.0 * s, 10.0 * s, 14.0 * s);
    let (ww, wh) = (window.width as f32, window.height as f32);
    let (width, height) = (
        window.width + 2 * margin as u32,
        window.height + 2 * margin as u32,
    );
    let distance = |x: f32, y: f32, dy: f32| {
        let qx = (x - margin - ww / 2.0).abs() - (ww / 2.0 - radius);
        let qy = (y - margin - dy - wh / 2.0).abs() - (wh / 2.0 - radius);
        qx.max(0.0).hypot(qy.max(0.0)) + qx.max(qy).min(0.0) - radius
    };
    let mut rgba = Vec::with_capacity(width as usize * height as usize * 4);
    for y in 0..height {
        for x in 0..width {
            let (px, py) = (x as f32 + 0.5, y as f32 + 0.5);
            let coverage = (0.5 - distance(px, py, 0.0)).clamp(0.0, 1.0);
            let shadow = 0.5 * (-(distance(px, py, sigma / 2.0).max(0.0) / sigma).powi(2)).exp();
            let alpha = coverage + shadow * (1.0 - coverage);
            if coverage > 0.0 {
                let (wx, wy) = (x - margin as u32, y - margin as u32);
                let i = ((wy * window.width + wx) * 4) as usize;
                for &c in &window.rgba[i..i + 3] {
                    rgba.push((f32::from(c) * coverage / alpha).round() as u8);
                }
            } else {
                rgba.extend([0, 0, 0]);
            }
            rgba.push((alpha * 255.0).round() as u8);
        }
    }
    Fixture {
        name: format!("`screenshots/{name}@{scale}x.png` + shadow"),
        image: Image {
            width,
            height,
            rgba,
        },
    }
}

/// SSIMULACRA2 against one reference, with the engine's metric (fast-ssim2) and its rule for
/// alpha: an opaque reference is scored as RGB; one with alpha as RGBA, which fast-ssim2
/// composites over a dark and a light background, keeping the lower score.
pub struct Scorer {
    reference: Ssimulacra2Reference,
    opaque: bool,
    width: u32,
    height: u32,
}

impl Scorer {
    pub fn new(image: &Image) -> Self {
        let opaque = image.opaque();
        let pixels = pack(&image.rgba, opaque);
        let slice = slice(&pixels, opaque, image.width, image.height);
        let reference =
            Ssimulacra2Reference::new_with_config(&slice, &Ssimulacra2Config::default())
                .expect("the metric takes the image");
        Self {
            reference,
            opaque,
            width: image.width,
            height: image.height,
        }
    }

    /// The score of RGBA pixels of the reference's size.
    pub fn score(&self, rgba: &[u8]) -> f64 {
        let pixels = pack(rgba, self.opaque);
        let slice = slice(&pixels, self.opaque, self.width, self.height);
        self.reference
            .compare_with_config(&slice, &Ssimulacra2Config::default())
            .expect("the metric scores the candidate")
    }
}

fn pack(rgba: &[u8], opaque: bool) -> Vec<u8> {
    if opaque {
        rgba.as_chunks::<4>()
            .0
            .iter()
            .flat_map(|p| [p[0], p[1], p[2]])
            .collect()
    } else {
        rgba.to_vec()
    }
}

fn slice(pixels: &[u8], opaque: bool, width: u32, height: u32) -> PixelSlice<'_> {
    let (channels, descriptor) = if opaque {
        (3, PixelDescriptor::RGB8_SRGB)
    } else {
        (4, PixelDescriptor::RGBA8_SRGB)
    };
    PixelSlice::new(pixels, width, height, width as usize * channels, descriptor)
        .expect("pixel layout")
}

/// Decodes a PNG, JPEG or WebP to RGBA8 with pure-Rust decoders independent of every encoder in
/// the survey. None when it does not decode.
pub fn decode(bytes: &[u8]) -> Option<Image> {
    if bytes.starts_with(b"\x89PNG") {
        let mut decoder = png::Decoder::new(std::io::Cursor::new(bytes));
        decoder.set_transformations(png::Transformations::ALPHA | png::Transformations::STRIP_16);
        let mut reader = decoder.read_info().ok()?;
        let mut buf = vec![0; reader.output_buffer_size()?];
        let info = reader.next_frame(&mut buf).ok()?;
        buf.truncate(info.buffer_size());
        let rgba = match info.color_type {
            png::ColorType::Rgba => buf,
            png::ColorType::Rgb => buf
                .as_chunks::<3>()
                .0
                .iter()
                .flat_map(|p| [p[0], p[1], p[2], 255])
                .collect(),
            png::ColorType::GrayscaleAlpha => buf
                .as_chunks::<2>()
                .0
                .iter()
                .flat_map(|p| [p[0], p[0], p[0], p[1]])
                .collect(),
            png::ColorType::Grayscale => buf.iter().flat_map(|&g| [g, g, g, 255]).collect(),
            png::ColorType::Indexed => return None,
        };
        return Some(Image {
            width: info.width,
            height: info.height,
            rgba,
        });
    }
    if bytes.starts_with(&[0xFF, 0xD8]) {
        let options = zune_jpeg::zune_core::options::DecoderOptions::default()
            .jpeg_set_out_colorspace(zune_jpeg::zune_core::colorspace::ColorSpace::RGBA);
        let mut decoder =
            zune_jpeg::JpegDecoder::new_with_options(std::io::Cursor::new(bytes), options);
        let rgba = decoder.decode().ok()?;
        let (width, height) = decoder.dimensions()?;
        return Some(Image {
            width: width as u32,
            height: height as u32,
            rgba,
        });
    }
    if bytes.starts_with(b"RIFF") {
        let mut decoder = image_webp::WebPDecoder::new(std::io::Cursor::new(bytes)).ok()?;
        let (width, height) = decoder.dimensions();
        let mut buf = vec![0; decoder.output_buffer_size()?];
        decoder.read_image(&mut buf).ok()?;
        let rgba = if decoder.has_alpha() {
            buf
        } else {
            buf.as_chunks::<3>()
                .0
                .iter()
                .flat_map(|p| [p[0], p[1], p[2], 255])
                .collect()
        };
        return Some(Image {
            width,
            height,
            rgba,
        });
    }
    None
}

/// The output of one encoder for one fixture at one target.
#[derive(Clone, Debug)]
pub struct Outcome {
    pub bytes: usize,
    pub score: f64,
    /// The setting the search picked (a quality, or a palette size), for the table.
    pub setting: String,
    /// Wall clock of the whole search, with decoding and scoring.
    pub search: Duration,
    /// Whether the output meets the target. False when nothing in the range passed: the output
    /// is then the top of the range, as the engine does.
    pub passed: bool,
}

impl Outcome {
    pub fn cell(&self) -> String {
        let miss = if self.passed { "" } else { " (misses)" };
        format!(
            "{:.1} KB, {:.1}{miss}, {}, {} ms",
            self.bytes as f64 / 1000.0,
            self.score,
            self.setting,
            self.search.as_millis()
        )
    }
}

/// Times `f`.
pub fn timed<T>(f: impl FnOnce() -> T) -> (T, Duration) {
    let start = Instant::now();
    let value = f();
    (value, start.elapsed())
}

/// The median time of `runs` calls of `f`.
pub fn median_time(runs: usize, mut f: impl FnMut()) -> Duration {
    let mut times: Vec<Duration> = (0..runs).map(|_| timed(&mut f).1).collect();
    times.sort();
    times[times.len() / 2]
}

/// The quality search the engine runs for JPEG and WebP, for an encoder `encode` (quality to
/// bytes): a binary search over [`QUALITIES`] for the lowest quality that meets `target`, which
/// is the smallest file when size grows with quality. When even the top misses, the output is
/// the top's, as in the engine. None when an encode or a decode fails.
pub fn quality_search(
    scorer: &Scorer,
    target: f64,
    encode: impl Fn(u8) -> Option<Vec<u8>>,
) -> Option<Outcome> {
    let start = Instant::now();
    let trial = |q: u8| -> Option<(Vec<u8>, f64)> {
        let bytes = encode(q)?;
        let decoded = decode(&bytes)?;
        let score = scorer.score(&decoded.rgba);
        Some((bytes, score))
    };
    let (mut lo, mut hi) = (*QUALITIES.start(), *QUALITIES.end());
    let top = trial(hi)?;
    if top.1 < target {
        return Some(Outcome {
            bytes: top.0.len(),
            score: top.1,
            setting: format!("q{hi}"),
            search: start.elapsed(),
            passed: false,
        });
    }
    let mut best = (hi, top);
    while lo < hi {
        let mid = (lo + hi) / 2;
        let result = trial(mid)?;
        if result.1 >= target {
            hi = mid;
            best = (mid, result);
        } else {
            lo = mid + 1;
        }
    }
    let (q, (bytes, score)) = best;
    Some(Outcome {
        bytes: bytes.len(),
        score,
        setting: format!("q{q}"),
        search: start.elapsed(),
        passed: true,
    })
}

/// The size, score and time of the engine's own output for `image` at `quality`, converted to
/// `format`: the current encoder through the shipped search.
pub fn engine_convert(
    image: &Image,
    scorer: &Scorer,
    format: scrunch_engine::ImageFormat,
    quality: scrunch_engine::Quality,
) -> Option<Outcome> {
    engine_convert_with(image, scorer, format, quality, false)
}

/// [`engine_convert`], with the engine's "Pure-Rust JPEG encoder" setting as `pure_rust_jpeg`
/// (#186).
pub fn engine_convert_with(
    image: &Image,
    scorer: &Scorer,
    format: scrunch_engine::ImageFormat,
    quality: scrunch_engine::Quality,
    pure_rust_jpeg: bool,
) -> Option<Outcome> {
    let input = image.to_png();
    let options = scrunch_engine::OptimizeOptions {
        quality,
        time_budget_ms: None,
        metadata: Default::default(),
        shrink_hdr: true,
        pure_rust_png: false,
        own_png_quantizer: false,
        pure_rust_webp: false,
        pure_rust_jpeg,
    };
    let (bytes, search) = timed(|| scrunch_engine::convert(input, format, options));
    let bytes = bytes.ok()?;
    let decoded = decode(&bytes)?;
    let score = scorer.score(&decoded.rgba);
    let target = match quality {
        scrunch_engine::Quality::Target { score } => score,
        _ => 100.0,
    };
    Some(Outcome {
        bytes: bytes.len(),
        score,
        setting: "engine".into(),
        search,
        passed: score >= target - 0.5,
    })
}

pub fn kb(bytes: usize) -> String {
    format!("{:.1} KB", bytes as f64 / 1000.0)
}

/// `candidate` against `current`, as a percentage change in size.
pub fn change(candidate: usize, current: usize) -> String {
    let pct = (candidate as f64 / current as f64 - 1.0) * 100.0;
    format!("{pct:+.0}%")
}
