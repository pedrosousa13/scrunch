//! The quality search on the fixture set: every output meets its preset's SSIMULACRA2 target,
//! decodes, and is never larger than the input.
mod common;

use common::{
    SCREENSHOTS, decode_rgb, decode_rgba, fixture, ssimulacra2, ssimulacra2_alpha,
    window_with_shadow,
};
use scrunch_engine::{BALANCED_SCORE, MetadataPolicy, OptimizeOptions, Quality, optimize};

/// The scores come from two implementations; allow for rounding differences between them.
const TOLERANCE: f64 = 0.5;

fn check_meets_target(name: &str, quality: Quality, target: f64) -> usize {
    check_meets_target_with(name, quality, target, false)
}

/// [`check_meets_target`], with the own PNG quantizer (#184) when `own_png_quantizer`.
fn check_meets_target_with(
    name: &str,
    quality: Quality,
    target: f64,
    own_png_quantizer: bool,
) -> usize {
    let input = fixture(name);
    let result = optimize(
        input.clone(),
        OptimizeOptions {
            quality,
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
                metadata: Default::default(),
                shrink_hdr: true,
                pure_rust_png: false,
                own_png_quantizer: false,
                pure_rust_webp: false,
                pure_rust_jpeg: false,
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
        check_meets_target(name, Quality::Balanced, BALANCED_SCORE);
        check_meets_target(name, Quality::Smallest, 70.0);
    }
}

/// The own quantizer (#184) meets the targets too, and the gradient wallpaper of
/// `screenshot.png` gets a palette at both presets, not the lossless output.
#[test]
fn with_the_own_quantizer_png_fixtures_meet_balanced_and_smallest_targets() {
    let lossless = check_meets_target("screenshot.png", Quality::Lossless, 100.0);
    for (quality, target) in [
        (Quality::Balanced, BALANCED_SCORE),
        (Quality::Smallest, 70.0),
    ] {
        let lossy = check_meets_target_with("screenshot.png", quality, target, true);
        assert!(lossy < lossless / 2, "{quality:?}: {lossy} bytes");
        check_meets_target_with("photo.png", quality, target, true);
    }
}

/// With the own quantizer (#184), every screenshot of the survey's png-quant table (#179), opaque
/// and as a window with a drop shadow, meets both presets' targets, by the independent score
/// too. With the test above, this covers every lossy PNG fixture of that table.
#[test]
fn with_the_own_quantizer_every_survey_screenshot_meets_balanced_and_smallest_targets() {
    for (name, _, _) in SCREENSHOTS {
        for scale in [1, 2] {
            let name = format!("screenshots/{name}@{scale}x.png");
            let shadowed = window_with_shadow(&name);
            for (quality, target) in [
                (Quality::Balanced, BALANCED_SCORE),
                (Quality::Smallest, 70.0),
            ] {
                check_meets_target_with(&name, quality, target, true);
                check_meets_target_rgba(&shadowed, quality, target, true);
            }
        }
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
            metadata: Default::default(),
            shrink_hdr: true,
            pure_rust_png: false,
            own_png_quantizer: false,
            pure_rust_webp: false,
            pure_rust_jpeg: false,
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
fn a_transparent_png_gets_a_lossy_palette_that_keeps_its_alpha() {
    let input = window_with_shadow("screenshots/settings@1x.png");
    let original = decode_rgba(&input);
    let lossless = check_meets_target_rgba(&input, Quality::Lossless, 100.0, false);
    // libimagequant, then the own quantizer (#184).
    for (quality, target, own) in [
        (Quality::Balanced, BALANCED_SCORE, false),
        (Quality::Smallest, 70.0, false),
        (Quality::Balanced, BALANCED_SCORE, true),
        (Quality::Smallest, 70.0, true),
    ] {
        let output = check_meets_target_rgba(&input, quality, target, own);
        assert!(
            output.len() < lossless.len(),
            "{quality:?}: not smaller than lossless"
        );
        let output = decode_rgba(&output);
        let alphas = original
            .pixels
            .chunks(4)
            .zip(output.pixels.chunks(4))
            .map(|(a, b)| (a[3], b[3]));
        let mut partial = 0;
        for (before, after) in alphas {
            if before == 0 {
                assert_eq!(after, 0, "{quality:?}: a transparent pixel became visible");
            }
            if after > 0 && after < 255 {
                partial += 1;
            }
        }
        assert!(
            partial > 1000,
            "{quality:?}: only {partial} partly transparent pixels left"
        );
    }
}

/// Like [`check_meets_target`], for an input with alpha: the score is checked the way the
/// reference SSIMULACRA2 scores transparent images. With the own PNG quantizer (#184) when
/// `own_png_quantizer`.
fn check_meets_target_rgba(
    input: &[u8],
    quality: Quality,
    target: f64,
    own_png_quantizer: bool,
) -> Vec<u8> {
    let result = optimize(
        input.to_vec(),
        OptimizeOptions {
            quality,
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
    assert!(
        result.bytes.len() <= input.len(),
        "{quality:?}: larger than input"
    );
    if quality != Quality::Lossless {
        assert!(
            result.report.score < 100.0,
            "{quality:?}: expected the lossy path"
        );
    }
    assert!(
        result.report.score >= target,
        "{quality:?}: reported score {} below {target}",
        result.report.score
    );
    let independent = ssimulacra2_alpha(&decode_rgba(input), &decode_rgba(&result.bytes));
    assert!(
        independent >= target - TOLERANCE,
        "{quality:?}: independent score {independent} below {target}"
    );
    result.bytes
}

#[test]
fn jpeg_fixture_meets_balanced_and_smallest_targets() {
    check_meets_target("photo-12mp.jpg", Quality::Balanced, BALANCED_SCORE);
    let smallest = check_meets_target("photo-12mp.jpg", Quality::Smallest, 70.0);

    assert!(smallest < fixture("photo-12mp.jpg").len());
}

/// The color profile is always kept; the EXIF only when the metadata policy keeps it all.
#[test]
fn lossy_jpeg_keeps_the_color_profile_and_exif() {
    let input = fixture("photo-12mp.jpg");
    let metadata = |bytes: &[u8]| {
        let mut decoder =
            zune_jpeg::JpegDecoder::new(zune_jpeg::zune_core::bytestream::ZCursor::new(bytes));
        decoder.decode_headers().unwrap();
        (decoder.icc_profile(), decoder.exif().cloned())
    };
    let (input_icc, input_exif) = metadata(&input);
    assert!(input_icc.is_some() && input_exif.is_some());
    for (keep_other, exif_kept) in [(true, true), (false, false)] {
        let options = OptimizeOptions {
            quality: Quality::Smallest,
            time_budget_ms: None,
            metadata: MetadataPolicy {
                remove_location: !keep_other,
                keep_other,
            },
            shrink_hdr: true,
            pure_rust_png: false,
            own_png_quantizer: false,
            pure_rust_webp: false,
            pure_rust_jpeg: false,
        };

        let result = optimize(input.clone(), options).unwrap();

        assert!(result.report.changed);
        let (icc, exif) = metadata(&result.bytes);
        assert_eq!(icc, input_icc, "ICC profile kept");
        assert_eq!(exif == input_exif, exif_kept, "EXIF kept: {exif_kept}");
    }
}
