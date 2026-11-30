//! Images at the engine's maximum (100 MP) under the 1 s budget (#40): the engine does not
//! start a step it cannot interrupt when the step's worst-case estimate, from the pixel count,
//! would end more than its slack (3 s) past the budget, and returns the best result so far or
//! the input, out of time. A flat image is the
//! cheapest content for every step, so the steps skipped here are skipped on any image this
//! size. In a file of its own: test files run one after another, so these images, 300 MB of
//! pixels each, are not held alongside other heavy tests.
mod common;

use scrunch_engine::{
    ImageFormat, MAX_PIXELS, OptimizeOptions, Quality, UnchangedReason, convert, optimize,
};

const BUDGET_MS: u64 = 1000;
const SIDE: u32 = 10_000;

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

fn under_budget(quality: Quality) -> OptimizeOptions {
    OptimizeOptions {
        quality,
        time_budget_ms: Some(BUDGET_MS),
        metadata: Default::default(),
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

/// The search is skipped, so every preset gets the fallback: the JPEG at the top quality the
/// search uses, which is also what Lossless makes.
#[test]
fn a_100_mp_png_converts_to_the_fallback_jpeg_at_every_preset() {
    let input = flat_png();
    let unlimited = OptimizeOptions {
        quality: Quality::Lossless,
        ..Default::default()
    };
    let fallback = convert(input.clone(), ImageFormat::Jpeg, unlimited).unwrap();

    for quality in [Quality::Lossless, Quality::Balanced, Quality::Smallest] {
        let output = convert(input.clone(), ImageFormat::Jpeg, under_budget(quality)).unwrap();

        assert!(output == fallback, "{quality:?}");
    }
}
