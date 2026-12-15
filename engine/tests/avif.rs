//! Converting to AVIF (#6): a lossy quality search for every image. Outputs are decoded with
//! macOS ImageIO, independently of the engine.
mod common;

use common::{decode_rgb, fixture, is_avif, ssimulacra2, to_png_with_imageio};
use scrunch_engine::{BALANCED_SCORE, ImageFormat, OptimizeOptions, Quality, convert};

fn options(quality: Quality) -> OptimizeOptions {
    OptimizeOptions {
        quality,
        time_budget_ms: None,
        metadata: Default::default(),
        shrink_hdr: true,
        pure_rust_png: false,
        own_png_quantizer: false,
        pure_rust_webp: false,
        pure_rust_jpeg: false,
    }
}

#[test]
#[cfg_attr(not(target_os = "macos"), ignore = "needs sips, which is macOS-only")]
fn a_photo_becomes_an_avif_that_meets_the_quality_target() {
    for (name, quality, target) in [
        ("photo.png", Quality::Balanced, BALANCED_SCORE),
        ("photo-12mp.jpg", Quality::Smallest, 70.0),
    ] {
        let input = fixture(name);

        let output = convert(input.clone(), ImageFormat::Avif, options(quality)).unwrap();

        assert!(is_avif(&output), "{name}");
        // A different SSIMULACRA2 implementation from the engine's: allow a little disagreement.
        let score = ssimulacra2(&decode_rgb(&input), &decode_rgb(&output));
        assert!(score >= target - 2.0, "{name}: {score}");
    }
}

#[test]
fn a_lower_quality_preset_makes_a_smaller_avif() {
    let input = fixture("photo.png");
    let size = |quality| {
        convert(input.clone(), ImageFormat::Avif, options(quality))
            .unwrap()
            .len()
    };

    let (lossless, balanced, smallest) = (
        size(Quality::Lossless),
        size(Quality::Balanced),
        size(Quality::Smallest),
    );

    assert!(
        lossless > balanced && balanced > smallest,
        "{lossless} {balanced} {smallest}"
    );
}

#[test]
#[cfg_attr(not(target_os = "macos"), ignore = "needs sips, which is macOS-only")]
fn at_lossless_an_avif_is_at_the_highest_quality_of_the_search() {
    let input = fixture("screenshots/code@2x.png");

    let output = convert(input.clone(), ImageFormat::Avif, options(Quality::Lossless)).unwrap();

    let score = ssimulacra2(&decode_rgb(&input), &decode_rgb(&output));
    // A fixed bar above Balanced: the search's top quality, not the preset's target.
    assert!(score >= 85.0, "{score}");
}

#[test]
#[cfg_attr(not(target_os = "macos"), ignore = "needs sips, which is macOS-only")]
fn transparency_survives_in_avif() {
    // 64 × 64: a color gradient with alpha rising from left to right.
    let (width, height) = (64u32, 64u32);
    let mut rgba = Vec::new();
    for y in 0..height {
        for x in 0..width {
            rgba.extend_from_slice(&[(x * 4) as u8, (y * 4) as u8, 128, (x * 4) as u8]);
        }
    }
    let mut input = Vec::new();
    {
        let mut encoder = png::Encoder::new(&mut input, width, height);
        encoder.set_color(png::ColorType::Rgba);
        let mut writer = encoder.write_header().unwrap();
        writer.write_image_data(&rgba).unwrap();
    }

    let output = convert(input, ImageFormat::Avif, options(Quality::Balanced)).unwrap();

    let png = to_png_with_imageio(&output);
    let mut decoder = png::Decoder::new(std::io::Cursor::new(&png));
    decoder.set_transformations(png::Transformations::normalize_to_color8());
    let mut reader = decoder.read_info().unwrap();
    let mut decoded = vec![0; reader.output_buffer_size().unwrap()];
    let info = reader.next_frame(&mut decoded).unwrap();
    assert_eq!(info.color_type, png::ColorType::Rgba);
    let worst = decoded
        .chunks(4)
        .zip(rgba.chunks(4))
        .map(|(out, input)| out[3].abs_diff(input[3]))
        .max()
        .unwrap();
    assert!(worst <= 8, "alpha off by up to {worst}");
}

/// The search covers ravif qualities up to 95. When nothing up to 95 meets the target, one more
/// trial at 100, the top of ravif's range, can: on this screenshot 95 scores about 89 and 100
/// about 91.
#[test]
#[cfg_attr(not(target_os = "macos"), ignore = "needs sips, which is macOS-only")]
fn when_the_search_range_misses_the_target_the_top_of_ravifs_range_is_tried() {
    let input = fixture("screenshots/code@2x.png");
    let at = |quality| convert(input.clone(), ImageFormat::Avif, options(quality)).unwrap();
    let top_of_search = at(Quality::Lossless);

    let output = at(Quality::Target { score: 90.0 });

    assert_ne!(output, top_of_search);
    let score = ssimulacra2(&decode_rgb(&input), &decode_rgb(&output));
    assert!(score >= 88.0, "{score}");
}

/// When even ravif's top quality misses the target, the output is that top-quality encode, as
/// JPEG returns its top quality.
#[test]
fn when_no_quality_meets_the_target_the_highest_quality_comes_back() {
    let input = fixture("screenshots/code@2x.png");
    let at = |quality| convert(input.clone(), ImageFormat::Avif, options(quality)).unwrap();
    let top_of_search = at(Quality::Lossless);

    let output = at(Quality::Target { score: 99.0 });

    assert!(is_avif(&output));
    assert!(output.len() > top_of_search.len());
}
