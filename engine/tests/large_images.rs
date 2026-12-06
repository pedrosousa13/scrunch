//! Images at the engine's maximum (100 MP) under the 1 s budget (#40): the engine does not
//! start a step it cannot interrupt when the step's worst-case estimate, from the pixel count,
//! would end more than its slack (3 s) past the budget, and returns the best result so far or
//! the input, out of time. A flat image is the
//! cheapest content for every step, so the steps skipped here are skipped on any image this
//! size. Noise, the worst case for every step, just above 6K (#10): the palette trial and the
//! lossless rewrite are skipped there too. In a file of its own: test files run one after
//! another, so these images, 300 MB of pixels each, are not held alongside other heavy tests.
mod common;

use std::sync::Mutex;
use std::time::{Duration, Instant};

use common::{OVERRUN, decode_rgb, jpeg_is_progressive};
use scrunch_engine::{
    ImageFormat, MAX_PIXELS, OptimizeOptions, Quality, UnchangedReason, convert, optimize,
};

const BUDGET_MS: u64 = 1000;
const SIDE: u32 = 10_000;
/// Just above a 6K display (6016 × 3384): about 21 MP.
const ABOVE_6K: (u32, u32) = (6200, 3384);

/// A 10000 × 10000 RGB PNG of one color.
fn flat_png() -> Vec<u8> {
    assert_eq!(u64::from(SIDE) * u64::from(SIDE), MAX_PIXELS);
    let rgb = vec![200u8; SIDE as usize * SIDE as usize * 3];
    let mut png = Vec::new();
    let mut encoder = png::Encoder::new(&mut png, SIDE, SIDE);
    encoder.set_color(png::ColorType::Rgb);
    encoder.set_compression(png::Compression::Fast);
    encoder
        .write_header()
        .unwrap()
        .write_image_data(&rgb)
        .unwrap();
    png
}

/// A `width` × `height` RGB PNG of noise, which no step compresses well.
fn noise_png(width: u32, height: u32) -> Vec<u8> {
    // xorshift64: the same noise every run.
    let mut state: u64 = 0x9E37_79B9_7F4A_7C15;
    let rgb: Vec<u8> = (0..width as usize * height as usize * 3)
        .map(|_| {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            state as u8
        })
        .collect();
    let mut png = Vec::new();
    let mut encoder = png::Encoder::new(&mut png, width, height);
    encoder.set_color(png::ColorType::Rgb);
    encoder.set_compression(png::Compression::Fast);
    encoder
        .write_header()
        .unwrap()
        .write_image_data(&rgb)
        .unwrap();
    png
}

/// The noise as a JPEG, at the top quality the search uses.
fn noise_jpeg(width: u32, height: u32) -> Vec<u8> {
    let unlimited = OptimizeOptions {
        quality: Quality::Lossless,
        ..Default::default()
    };
    convert(noise_png(width, height), ImageFormat::Jpeg, unlimited).unwrap()
}

/// `optimize` at every preset under the budget gives `input` back, out of time.
fn assert_unchanged_out_of_time(input: &[u8]) {
    for quality in [Quality::Lossless, Quality::Balanced, Quality::Smallest] {
        let result = optimize(input.to_vec(), under_budget(quality)).unwrap();

        assert!(!result.report.changed, "{quality:?}");
        assert_eq!(result.bytes, input, "{quality:?}");
        assert_eq!(
            result.report.unchanged_reason,
            Some(UnchangedReason::OutOfTime),
            "{quality:?}"
        );
    }
}

/// The palette trial is skipped; the oxipng compression runs and finds nothing smaller.
#[test]
fn a_noisy_png_above_6k_comes_back_unchanged_out_of_time_at_every_preset() {
    assert_unchanged_out_of_time(&noise_png(ABOVE_6K.0, ABOVE_6K.1));
}

/// The lossless rewrite is skipped; the quality search finds nothing smaller that passes.
#[test]
fn a_noisy_jpeg_above_6k_comes_back_unchanged_out_of_time_at_every_preset() {
    assert_unchanged_out_of_time(&noise_jpeg(ABOVE_6K.0, ABOVE_6K.1));
}

fn under_budget(quality: Quality) -> OptimizeOptions {
    OptimizeOptions {
        quality,
        time_budget_ms: Some(BUDGET_MS),
        metadata: Default::default(),
        shrink_hdr: true,
        pure_rust_png: false,
        own_png_quantizer: false,
        pure_rust_webp: false,
        pure_rust_jpeg: false,
    }
}

#[test]
fn a_100_mp_png_comes_back_unchanged_out_of_time_at_every_preset() {
    let input = flat_png();

    for quality in [Quality::Lossless, Quality::Balanced, Quality::Smallest] {
        let result = optimize(input.clone(), under_budget(quality)).unwrap();

        assert!(!result.report.changed, "{quality:?}");
        assert_eq!(result.bytes, input, "{quality:?}");
        assert_eq!(
            result.report.unchanged_reason,
            Some(UnchangedReason::OutOfTime),
            "{quality:?}"
        );
    }
}

/// The lossless rewrite and the quality search's first step are both skipped.
#[test]
fn a_100_mp_jpeg_comes_back_unchanged_out_of_time_at_every_preset() {
    let unlimited = OptimizeOptions {
        quality: Quality::Lossless,
        ..Default::default()
    };
    let input = convert(flat_png(), ImageFormat::Jpeg, unlimited).unwrap();

    for quality in [Quality::Lossless, Quality::Balanced, Quality::Smallest] {
        let result = optimize(input.clone(), under_budget(quality)).unwrap();

        assert!(!result.report.changed, "{quality:?}");
        assert_eq!(result.bytes, input, "{quality:?}");
        assert_eq!(
            result.report.unchanged_reason,
            Some(UnchangedReason::OutOfTime),
            "{quality:?}"
        );
    }
}

/// The search is skipped, so every preset gets the fallback. At this size the full fallback
/// encode (jpegli's progressive scans at the top quality the search uses, about 2 s on noise
/// here, up to 4 s on a busy Mac) could end past the slack, so it is the faster sequential
/// encode at the same quality instead (#10): a valid JPEG, larger, made in about a third of the
/// time.
#[test]
fn a_100_mp_png_converts_to_the_fast_fallback_jpeg_at_every_preset() {
    let input = flat_png();
    let unlimited = OptimizeOptions {
        quality: Quality::Lossless,
        ..Default::default()
    };
    let full = convert(input.clone(), ImageFormat::Jpeg, unlimited).unwrap();
    assert!(jpeg_is_progressive(&full));

    for quality in [Quality::Lossless, Quality::Balanced, Quality::Smallest] {
        let output = convert(input.clone(), ImageFormat::Jpeg, under_budget(quality)).unwrap();

        assert!(!jpeg_is_progressive(&output), "{quality:?}");
        let decoded = decode_rgb(&output);
        assert_eq!(
            (decoded.width, decoded.height),
            (SIDE as usize, SIDE as usize),
            "{quality:?}"
        );
    }
}

/// How long the app waits for a reply: `DecoderHelper.requestTimeout`, the budget plus
/// `DecoderHelper.lastStepMargin` (4 s), in app/Sources/ScrunchDecoderProtocol/DecoderXPC.swift.
/// The timed calls end at least [`OVERRUN`] before it, for the XPC transfer and a busier Mac.
const REQUEST_TIMEOUT: Duration = Duration::from_millis(BUDGET_MS + 4000);
/// The timing tests run one at a time, so that none slows another down.
static ONE_AT_A_TIME: Mutex<()> = Mutex::new(());

/// Runs `call` at every preset and checks that each run ends inside the request timeout.
fn assert_inside_the_request_timeout(name: &str, call: impl Fn(Quality)) {
    let _one = ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
    for quality in [Quality::Lossless, Quality::Balanced, Quality::Smallest] {
        let start = Instant::now();
        call(quality);
        let elapsed = start.elapsed();

        assert!(
            elapsed + OVERRUN <= REQUEST_TIMEOUT,
            "{name}, {quality:?}: took {elapsed:?}"
        );
    }
}

#[test]
#[ignore = "timing"]
fn timing_a_noisy_png_above_6k_ends_inside_the_request_timeout() {
    let input = noise_png(ABOVE_6K.0, ABOVE_6K.1);
    assert_inside_the_request_timeout("noisy PNG above 6K", |quality| {
        optimize(input.clone(), under_budget(quality)).unwrap();
    });
}

#[test]
#[ignore = "timing"]
fn timing_a_noisy_jpeg_above_6k_ends_inside_the_request_timeout() {
    let input = noise_jpeg(ABOVE_6K.0, ABOVE_6K.1);
    assert_inside_the_request_timeout("noisy JPEG above 6K", |quality| {
        optimize(input.clone(), under_budget(quality)).unwrap();
    });
}

#[test]
#[ignore = "timing"]
fn timing_a_noisy_100_mp_png_converts_to_jpeg_inside_the_request_timeout() {
    let input = noise_png(SIDE, SIDE);
    assert_inside_the_request_timeout("noisy 100 MP PNG to JPEG", |quality| {
        convert(input.clone(), ImageFormat::Jpeg, under_budget(quality)).unwrap();
    });
}
