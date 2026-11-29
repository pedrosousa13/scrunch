//! The quality search on the fixture set: every output meets its preset's SSIMULACRA2 target,
//! decodes, and is never larger than the input.
mod common;

use common::{decode_rgb, fixture, ssimulacra2};
use scrunch_engine::{OptimizeOptions, Quality, optimize};

/// The scores come from two implementations; allow for rounding differences between them.
const TOLERANCE: f64 = 0.5;

fn check_meets_target(name: &str, quality: Quality, target: f64) -> usize {
    let input = fixture(name);
    let result = optimize(
        input.clone(),
        OptimizeOptions {
            quality,
            time_budget_ms: None,
        },
    )
    .unwrap();

    assert!(
        result.bytes.len() <= input.len(),
        "{name} {quality:?}: larger than input"
    );
    assert!(
        result.report.score >= target,
        "{name} {quality:?}: reported score {} below {target}",
        result.report.score
    );
    let independent = ssimulacra2(&decode_rgb(&input), &decode_rgb(&result.bytes));
    assert!(
        independent >= target - TOLERANCE,
        "{name} {quality:?}: independent score {independent} below {target}"
    );
    result.bytes.len()
}

#[test]
fn lossless_keeps_every_fixture_pixel_identical() {
    for name in ["screenshot.png", "photo.png", "photo-12mp.jpg"] {
        let input = fixture(name);
        let result = optimize(
            input.clone(),
            OptimizeOptions {
                quality: Quality::Lossless,
                time_budget_ms: None,
            },
        )
        .unwrap();

        assert!(result.bytes.len() <= input.len(), "{name}");
        assert_eq!(result.report.score, 100.0, "{name}");
        assert_eq!(
            decode_rgb(&result.bytes).pixels,
            decode_rgb(&input).pixels,
            "{name}"
        );
    }
}

#[test]
fn png_fixtures_meet_balanced_and_smallest_targets() {
    for name in ["screenshot.png", "photo.png"] {
        check_meets_target(name, Quality::Balanced, 85.0);
        check_meets_target(name, Quality::Smallest, 70.0);
    }
}

#[test]
fn smallest_shrinks_a_screenshot_further_than_lossless() {
    let lossless = check_meets_target("screenshot.png", Quality::Lossless, 100.0);
    let smallest = check_meets_target("screenshot.png", Quality::Smallest, 70.0);

    assert!(
        smallest < lossless,
        "smallest {smallest} >= lossless {lossless}"
    );
}

#[test]
fn an_explicit_target_score_is_met() {
    check_meets_target("photo.png", Quality::Target { score: 60.0 }, 60.0);
}

#[test]
fn lossy_png_keeps_the_pixel_density_so_it_pastes_at_the_same_size() {
    // A crop of the photo: palettes shrink it far below what lossless can.
    let photo = decode_rgb(&fixture("photo.png"));
    let (width, height) = (256u32, 256u32);
    let rgb: Vec<u8> = (0..height as usize)
        .flat_map(|y| {
            let start = (y * photo.width) * 3;
            photo.pixels[start..start + width as usize * 3].to_vec()
        })
        .collect();
    let mut input = Vec::new();
    {
        let mut encoder = png::Encoder::new(&mut input, width, height);
        encoder.set_color(png::ColorType::Rgb);
        encoder.set_pixel_dims(Some(png::PixelDimensions {
            xppu: 5669,
            yppu: 5669,
            unit: png::Unit::Meter,
        }));
        encoder
            .write_header()
            .unwrap()
            .write_image_data(&rgb)
            .unwrap();
    }

    let result = optimize(
        input,
        OptimizeOptions {
            quality: Quality::Smallest,
            time_budget_ms: None,
        },
    )
    .unwrap();

    assert!(result.report.score < 100.0, "expected the lossy path");
    let decoder = png::Decoder::new(std::io::Cursor::new(&result.bytes));
    let reader = decoder.read_info().unwrap();
    let dims = reader.info().pixel_dims.expect("pHYs kept");
    assert_eq!((dims.xppu, dims.yppu), (5669, 5669));
}

#[test]
fn jpeg_fixture_meets_balanced_and_smallest_targets() {
    check_meets_target("photo-12mp.jpg", Quality::Balanced, 85.0);
    let smallest = check_meets_target("photo-12mp.jpg", Quality::Smallest, 70.0);

    assert!(smallest < fixture("photo-12mp.jpg").len());
}

#[test]
fn lossy_jpeg_keeps_the_color_profile_and_exif() {
    let input = fixture("photo-12mp.jpg");
    let result = optimize(
        input.clone(),
        OptimizeOptions {
            quality: Quality::Smallest,
            time_budget_ms: None,
        },
    )
    .unwrap();
    assert!(result.report.changed);

    let metadata = |bytes: &[u8]| {
        let mut decoder =
            zune_jpeg::JpegDecoder::new(zune_jpeg::zune_core::bytestream::ZCursor::new(bytes));
        decoder.decode_headers().unwrap();
        (decoder.icc_profile(), decoder.exif().cloned())
    };
    let (icc, exif) = metadata(&result.bytes);
    assert!(icc.is_some(), "ICC profile kept");
    assert!(exif.is_some(), "EXIF kept");
    assert_eq!((icc, exif), metadata(&input));
}
