//! Converting to WebP (#6): lossless for graphics, a lossy quality search for photos. Outputs
//! are decoded with macOS ImageIO, independently of the engine.
mod common;

use common::{decode_rgb, fixture, is_webp, ssimulacra2, to_png_with_imageio};
use scrunch_engine::{BALANCED_SCORE, EngineError, ImageFormat, OptimizeOptions, Quality, convert};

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

/// True for a lossless WebP: its image data is a VP8L chunk, not VP8 (lossy).
fn is_lossless(webp: &[u8]) -> bool {
    assert!(is_webp(webp), "not a WebP");
    let mut at = 12;
    while let Some(header) = webp.get(at..at + 8) {
        match &header[..4] {
            b"VP8L" => return true,
            b"VP8 " => return false,
            _ => {}
        }
        let len = u32::from_le_bytes(header[4..].try_into().unwrap()) as usize;
        at += 8 + len + len % 2;
    }
    panic!("no image data in the WebP");
}

#[test]
#[cfg_attr(not(target_os = "macos"), ignore = "needs sips, which is macOS-only")]
fn a_graphic_becomes_a_lossless_webp_with_the_same_pixels() {
    let input = fixture("screenshots/settings@2x.png");

    let output = convert(input.clone(), ImageFormat::WebP, options(Quality::Balanced)).unwrap();

    assert!(is_lossless(&output));
    assert_eq!(decode_rgb(&output).pixels, decode_rgb(&input).pixels);
}

#[test]
#[cfg_attr(not(target_os = "macos"), ignore = "needs sips, which is macOS-only")]
fn a_photo_becomes_a_lossy_webp_that_meets_the_quality_target() {
    for (name, quality, target) in [
        ("photo.png", Quality::Balanced, BALANCED_SCORE),
        ("photo-12mp.jpg", Quality::Smallest, 70.0),
    ] {
        let input = fixture(name);

        let output = convert(input.clone(), ImageFormat::WebP, options(quality)).unwrap();

        assert!(!is_lossless(&output), "{name}");
        // A different SSIMULACRA2 implementation from the engine's: allow a little disagreement.
        let score = ssimulacra2(&decode_rgb(&input), &decode_rgb(&output));
        assert!(score >= target - 2.0, "{name}: {score}");
    }
}

#[test]
#[cfg_attr(not(target_os = "macos"), ignore = "needs sips, which is macOS-only")]
fn at_lossless_a_photo_becomes_a_lossless_webp() {
    let input = fixture("photo.png");

    let output = convert(input.clone(), ImageFormat::WebP, options(Quality::Lossless)).unwrap();

    assert!(is_lossless(&output));
    assert_eq!(decode_rgb(&output).pixels, decode_rgb(&input).pixels);
}

#[test]
#[cfg_attr(not(target_os = "macos"), ignore = "needs sips, which is macOS-only")]
fn transparency_survives_in_webp() {
    // 2 × 2: opaque red, half-transparent green, fully transparent blue, opaque white.
    let rgba = [
        255, 0, 0, 255, 0, 255, 0, 128, 0, 0, 255, 0, 255, 255, 255, 255,
    ];
    let mut input = Vec::new();
    {
        let mut encoder = png::Encoder::new(&mut input, 2, 2);
        encoder.set_color(png::ColorType::Rgba);
        let mut writer = encoder.write_header().unwrap();
        writer.write_image_data(&rgba).unwrap();
    }

    let output = convert(input, ImageFormat::WebP, options(Quality::Balanced)).unwrap();

    let png = to_png_with_imageio(&output);
    let mut reader = png::Decoder::new(std::io::Cursor::new(&png))
        .read_info()
        .unwrap();
    let mut decoded = vec![0; reader.output_buffer_size().unwrap()];
    let info = reader.next_frame(&mut decoded).unwrap();
    assert_eq!(info.color_type, png::ColorType::Rgba);
    let alpha: Vec<u8> = decoded.chunks(4).map(|p| p[3]).collect();
    assert_eq!(alpha, [255, 128, 0, 255]);
}

/// libwebp takes at most 16383 pixels a side; the engine accepts up to 65535.
#[test]
fn an_image_wider_than_webp_allows_is_refused_up_front() {
    let width = 16_384;
    let mut input = Vec::new();
    {
        let mut encoder = png::Encoder::new(&mut input, width, 1);
        encoder.set_color(png::ColorType::Grayscale);
        let mut writer = encoder.write_header().unwrap();
        writer.write_image_data(&vec![128; width as usize]).unwrap();
    }

    let result = convert(input, ImageFormat::WebP, options(Quality::Balanced));

    assert!(
        matches!(&result, Err(EngineError::CannotConvert { reason }) if reason.contains("16383")),
        "{result:?}"
    );
}
