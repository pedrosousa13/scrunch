//! The "Pure-Rust JPEG encoder" setting (#186): JPEG from zenjpeg instead of jpegli and mozjpeg.
//! Outputs are decoded with zune-jpeg and scored with a second SSIMULACRA2 implementation.
mod common;

use common::{decode_rgb, fixture, ssimulacra2};
use scrunch_engine::{
    BALANCED_SCORE, ImageFormat, MetadataPolicy, OptimizeOptions, Quality, SMALLEST_SCORE, convert,
    optimize,
};

/// The scores come from two implementations; allow for rounding differences between them.
const TOLERANCE: f64 = 0.5;

fn options(quality: Quality, metadata: MetadataPolicy, pure_rust_jpeg: bool) -> OptimizeOptions {
    OptimizeOptions {
        quality,
        time_budget_ms: None,
        metadata,
        shrink_hdr: true,
        pure_rust_png: false,
        own_png_quantizer: false,
        pure_rust_webp: false,
        pure_rust_jpeg,
    }
}

/// Every APPn and COM segment before the first scan, with its marker, in order.
fn app_segments(jpeg: &[u8]) -> Vec<(u8, Vec<u8>)> {
    let mut segments = Vec::new();
    let mut at = 2;
    while let [0xFF, marker, high, low, ..] = jpeg[at..] {
        let end = at + 2 + usize::from(u16::from_be_bytes([high, low]));
        if marker == 0xDA {
            break;
        }
        if matches!(marker, 0xE0..=0xEF | 0xFE) {
            segments.push((marker, jpeg[at + 4..end].to_vec()));
        }
        at = end;
    }
    segments
}

#[test]
fn with_the_setting_a_jpeg_is_re_encoded_to_meet_the_target() {
    for name in ["photos/sky.jpg", "photos/beach.jpg"] {
        for (quality, target) in [
            (Quality::Balanced, BALANCED_SCORE),
            (Quality::Smallest, SMALLEST_SCORE),
        ] {
            let what = format!("{name} {quality:?}");
            let input = fixture(name);
            let on = optimize(input.clone(), options(quality, Default::default(), true)).unwrap();
            let off = optimize(input.clone(), options(quality, Default::default(), false)).unwrap();

            assert!(on.bytes.len() < input.len(), "{what}: not smaller");
            assert_ne!(on.bytes, off.bytes, "{what}: zenjpeg did not write it");
            assert!(on.report.score >= target, "{what}: {}", on.report.score);
            let independent = ssimulacra2(&decode_rgb(&input), &decode_rgb(&on.bytes));
            assert!(independent >= target - TOLERANCE, "{what}: {independent}");
        }
    }
}

#[test]
fn with_the_setting_a_png_converts_to_a_jpeg_that_meets_the_target() {
    let input = fixture("mixed/card-over-photo.png");

    let on = convert(
        input.clone(),
        ImageFormat::Jpeg,
        options(Quality::Balanced, Default::default(), true),
    )
    .unwrap();
    let off = convert(
        input.clone(),
        ImageFormat::Jpeg,
        options(Quality::Balanced, Default::default(), false),
    )
    .unwrap();

    assert_ne!(on, off, "zenjpeg did not write it");
    let independent = ssimulacra2(&decode_rgb(&input), &decode_rgb(&on));
    assert!(independent >= BALANCED_SCORE - TOLERANCE, "{independent}");
}

/// The Metadata policy keeps and removes the same segments, in the same order, with the setting
/// on as with it off: from a JPEG re-encoded and from a PNG converted to JPEG.
#[test]
fn the_metadata_policy_keeps_the_same_markers_with_either_encoder() {
    let photo = convert(
        fixture("photos/beach.jpg"),
        ImageFormat::Png,
        options(Quality::Lossless, Default::default(), false),
    )
    .unwrap();
    let camera_png = common::png_with_chunks(&photo, &common::camera_png_chunks());
    let camera_jpeg = common::jpeg_with_segments(
        &fixture("photos/beach.jpg"),
        &common::camera_jpeg_segments(),
    );
    for remove_location in [false, true] {
        for keep_other in [false, true] {
            let policy = MetadataPolicy {
                remove_location,
                keep_other,
            };
            let what = format!("{policy:?}");
            let run = |pure_rust_jpeg| {
                let options = options(Quality::Balanced, policy, pure_rust_jpeg);
                let optimized = optimize(camera_jpeg.clone(), options.clone()).unwrap();
                assert!(optimized.bytes.len() < camera_jpeg.len(), "{what}");
                let converted = convert(camera_png.clone(), ImageFormat::Jpeg, options).unwrap();
                (optimized.bytes, converted)
            };
            let (on, off) = (run(true), run(false));

            assert_ne!(on.0, off.0, "{what}: zenjpeg did not write it");
            assert_eq!(app_segments(&on.0), app_segments(&off.0), "{what}");
            assert_eq!(app_segments(&on.1), app_segments(&off.1), "{what}");
            assert!(!app_segments(&on.0).is_empty(), "{what}");
        }
    }
}

/// The lossless rewrite (#200): the Metadata policy keeps and removes the same segments, in the
/// same order, with the setting on as with it off, where zenjpeg rewrites the JPEG instead of
/// mozjpeg. Lossless gives the rewrite or the input.
#[test]
fn the_metadata_policy_keeps_the_same_markers_with_either_rewrite() {
    let camera_jpeg = common::jpeg_with_segments(
        &fixture("photos/beach.jpg"),
        &common::camera_jpeg_segments(),
    );
    for remove_location in [false, true] {
        for keep_other in [false, true] {
            let policy = MetadataPolicy {
                remove_location,
                keep_other,
            };
            let what = format!("{policy:?}");
            let run = |pure_rust_jpeg| {
                let options = options(Quality::Lossless, policy, pure_rust_jpeg);
                optimize(camera_jpeg.clone(), options).unwrap().bytes
            };
            let (on, off) = (run(true), run(false));

            assert!(on.len() < camera_jpeg.len(), "{what}");
            assert_ne!(on, off, "{what}: zenjpeg did not rewrite it");
            assert!(
                decode_rgb(&on).pixels == decode_rgb(&camera_jpeg).pixels,
                "{what}"
            );
            assert_eq!(app_segments(&on), app_segments(&off), "{what}");
            assert!(!app_segments(&on).is_empty(), "{what}");
        }
    }
}

/// A zenjpeg rewrite that is not smaller than the input keeps the input (#200): a JPEG that
/// zenjpeg already rewrote gives the same scans again.
#[test]
fn a_rewrite_that_is_not_smaller_keeps_the_input() {
    let lossless = options(Quality::Lossless, Default::default(), true);
    let rewritten = optimize(fixture("photos/beach.jpg"), lossless.clone()).unwrap();

    let again = optimize(rewritten.bytes.clone(), lossless).unwrap();

    assert!(rewritten.report.changed);
    assert!(again.bytes == rewritten.bytes);
    assert!(!again.report.changed);
}
