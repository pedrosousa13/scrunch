//! The "Pure-Rust WebP encoder" setting (#185): lossy WebP from zenwebp instead of libwebp.
//! Outputs are decoded with image-webp, so these tests run without macOS.
mod common;

use common::{Rgba, decode_rgba, fixture, ssimulacra2_alpha};
use scrunch_engine::{
    BALANCED_SCORE, ImageFormat, MetadataPolicy, OptimizeOptions, Quality, SMALLEST_SCORE, convert,
};

fn options(quality: Quality, pure_rust_webp: bool) -> OptimizeOptions {
    OptimizeOptions {
        quality,
        time_budget_ms: None,
        metadata: Default::default(),
        shrink_hdr: true,
        pure_rust_png: false,
        own_png_quantizer: false,
        pure_rust_webp,
        pure_rust_jpeg: false,
    }
}

/// Decodes a WebP to RGBA8 with image-webp.
fn decode_webp(bytes: &[u8]) -> Rgba {
    let mut decoder = image_webp::WebPDecoder::new(std::io::Cursor::new(bytes)).unwrap();
    let (width, height) = decoder.dimensions();
    let mut buf = vec![0; decoder.output_buffer_size().unwrap()];
    decoder.read_image(&mut buf).unwrap();
    let pixels = if decoder.has_alpha() {
        buf
    } else {
        buf.chunks(3)
            .flat_map(|p| [p[0], p[1], p[2], 255])
            .collect()
    };
    Rgba {
        width: width as usize,
        height: height as usize,
        pixels,
    }
}

/// The names of a WebP's chunks, in order.
fn chunks(webp: &[u8]) -> Vec<String> {
    assert_eq!(&webp[..4], b"RIFF");
    assert_eq!(&webp[8..12], b"WEBP");
    let mut names = Vec::new();
    let mut at = 12;
    while let Some(header) = webp.get(at..at + 8) {
        names.push(String::from_utf8_lossy(&header[..4]).into_owned());
        let len = u32::from_le_bytes(header[4..].try_into().unwrap()) as usize;
        at += 8 + len + len % 2;
    }
    assert_eq!(at, webp.len(), "chunks do not fill the file");
    names
}

/// A crop of the photo fixture with a transparent band down its left side and a half-
/// transparent one beside it, as a PNG, so the lossy output must carry alpha.
fn photo_with_alpha() -> Vec<u8> {
    let photo = decode_rgba(&fixture("photo.png"));
    let (width, height) = (480, 320);
    let mut rgba = Vec::with_capacity(width * height * 4);
    for y in 0..height {
        for x in 0..width {
            let i = (y * photo.width + x) * 4;
            let alpha = match x {
                0..40 => 0,
                40..80 => 128,
                _ => 255,
            };
            rgba.extend_from_slice(&photo.pixels[i..i + 3]);
            rgba.push(alpha);
        }
    }
    common::encode_rgba(width as u32, height as u32, &rgba)
}

#[test]
fn with_the_setting_a_photo_becomes_a_lossy_webp_that_meets_the_target() {
    for (name, quality, target) in [
        ("photo.png", Quality::Balanced, BALANCED_SCORE),
        ("photos/sky.jpg", Quality::Smallest, SMALLEST_SCORE),
    ] {
        let input = fixture(name);

        let on = convert(input.clone(), ImageFormat::WebP, options(quality, true)).unwrap();
        let off = convert(input.clone(), ImageFormat::WebP, options(quality, false)).unwrap();

        assert!(
            chunks(&on).contains(&"VP8 ".to_string()),
            "{name}: not lossy"
        );
        assert_ne!(on, off, "{name}: the setting changed nothing");
        let original = common::decode_rgb(&input);
        let original = Rgba {
            width: original.width,
            height: original.height,
            pixels: original
                .pixels
                .chunks(3)
                .flat_map(|p| [p[0], p[1], p[2], 255])
                .collect(),
        };
        // A different SSIMULACRA2 implementation from the engine's: allow a little disagreement.
        let score = ssimulacra2_alpha(&original, &decode_webp(&on));
        assert!(score >= target - 2.0, "{name}: {score}");
    }
}

#[test]
fn with_the_setting_a_photo_keeps_its_transparency() {
    let input = photo_with_alpha();

    let output = convert(
        input.clone(),
        ImageFormat::WebP,
        options(Quality::Balanced, true),
    )
    .unwrap();

    assert!(
        chunks(&output).contains(&"ALPH".to_string()),
        "{:?}",
        chunks(&output)
    );
    let decoded = decode_webp(&output);
    let alpha = |x: usize| decoded.pixels[(10 * decoded.width + x) * 4 + 3];
    assert_eq!((alpha(10), alpha(60), alpha(200)), (0, 128, 255));
    let score = ssimulacra2_alpha(&decode_rgba(&input), &decoded);
    assert!(score >= BALANCED_SCORE - 2.0, "{score}");
}

/// A 256 × 256 crop of the photo fixture with a Display P3 profile and a phone's metadata
/// (EXIF with a GPS position, XMP, a comment), as a PNG.
fn photo_with_metadata() -> Vec<u8> {
    photo_with_metadata_and(|_| 255)
}

/// As [`photo_with_metadata`], with the alpha of each column from `alpha`.
fn photo_with_metadata_and(alpha: impl Fn(usize) -> u8) -> Vec<u8> {
    let photo = decode_rgba(&fixture("photo.png"));
    let mut info = png::Info::with_size(256, 256);
    info.color_type = png::ColorType::Rgba;
    info.bit_depth = png::BitDepth::Eight;
    let profile = moxcms::ColorProfile::new_display_p3().encode().unwrap();
    info.icc_profile = Some(profile.into());
    let mut rgba = Vec::with_capacity(256 * 256 * 4);
    for y in 0..256 {
        let at = ((y + 600) * photo.width + 800) * 4;
        for (x, pixel) in photo.pixels[at..at + 256 * 4].chunks(4).enumerate() {
            rgba.extend_from_slice(&pixel[..3]);
            rgba.push(alpha(x));
        }
    }
    let mut png = Vec::new();
    {
        let encoder = png::Encoder::with_info(&mut png, info).unwrap();
        encoder
            .write_header()
            .unwrap()
            .write_image_data(&rgba)
            .unwrap();
    }
    common::png_with_chunks(&png, &common::camera_png_chunks())
}

#[test]
fn the_metadata_policy_gives_the_same_chunks_with_the_setting_on_and_off() {
    let input = photo_with_metadata();
    for (metadata, expected) in [
        (
            MetadataPolicy {
                remove_location: false,
                keep_other: true,
            },
            ["VP8X", "ICCP", "VP8 ", "EXIF", "XMP "].as_slice(),
        ),
        (
            MetadataPolicy::default(),
            ["VP8X", "ICCP", "VP8 "].as_slice(),
        ),
    ] {
        let convert_with = |pure_rust_webp| {
            let options = OptimizeOptions {
                metadata,
                ..options(Quality::Balanced, pure_rust_webp)
            };
            convert(input.clone(), ImageFormat::WebP, options).unwrap()
        };

        let (on, off) = (convert_with(true), convert_with(false));

        assert_eq!(chunks(&on), expected, "{metadata:?}");
        assert_eq!(chunks(&on), chunks(&off), "{metadata:?}");
        assert_ne!(on, off, "{metadata:?}: the setting changed nothing");
        assert_eq!(
            common::has_gps_exif(&on),
            !metadata.remove_location,
            "{metadata:?}"
        );
        assert_eq!(
            common::exif_tags(&on),
            common::exif_tags(&off),
            "{metadata:?}"
        );
    }
}

/// The VP8X flags byte: ICC 0x20, alpha 0x10, EXIF 0x08, XMP 0x04, animation 0x02.
fn vp8x_flags(webp: &[u8]) -> u8 {
    assert_eq!(&webp[12..16], b"VP8X");
    webp[20]
}

/// Alpha, an ICC profile, EXIF and XMP together with zenwebp's bitstream: the VP8X flags name
/// each chunk that is there, ICCP comes before ALPH, and EXIF and XMP follow the metadata policy.
#[test]
fn with_the_setting_alpha_icc_and_exif_give_the_right_chunks_and_flags() {
    let input = photo_with_metadata_and(|x| if x < 32 { 0 } else { 255 });
    for (metadata, expected, flags) in [
        (
            MetadataPolicy {
                remove_location: false,
                keep_other: true,
            },
            ["VP8X", "ICCP", "ALPH", "VP8 ", "EXIF", "XMP "].as_slice(),
            0x20 | 0x10 | 0x08 | 0x04,
        ),
        (
            MetadataPolicy::default(),
            ["VP8X", "ICCP", "ALPH", "VP8 "].as_slice(),
            0x20 | 0x10,
        ),
    ] {
        let options = OptimizeOptions {
            metadata,
            ..options(Quality::Balanced, true)
        };

        let output = convert(input.clone(), ImageFormat::WebP, options).unwrap();

        assert_eq!(chunks(&output), expected, "{metadata:?}");
        assert_eq!(vp8x_flags(&output), flags, "{metadata:?}");
        assert_eq!(
            common::has_gps_exif(&output),
            !metadata.remove_location,
            "{metadata:?}"
        );
        let decoded = decode_webp(&output);
        assert_eq!(decoded.pixels[3], 0, "{metadata:?}: alpha lost");
    }
}

/// The 12 fixtures the engine writes as lossless WebP, as in the parity bar (#179): the five 2x
/// screenshots, the same with a transparent shadow, the large screenshot and the card over a
/// photo.
fn lossless_fixtures() -> Vec<(String, Vec<u8>)> {
    let screenshots = common::SCREENSHOTS.map(|(name, _, _)| format!("screenshots/{name}@2x.png"));
    let mut fixtures: Vec<(String, Vec<u8>)> = screenshots
        .iter()
        .map(|name| (name.clone(), fixture(name)))
        .collect();
    for name in &screenshots {
        fixtures.push((format!("{name} + shadow"), common::window_with_shadow(name)));
    }
    for name in ["screenshot.png", "mixed/card-over-photo.png"] {
        fixtures.push((name.to_string(), fixture(name)));
    }
    fixtures
}

/// Lossless WebP stays with libwebp with the setting on (zenwebp missed the time bar, #185), so
/// this does not test zenwebp: it checks that the setting leaves lossless output the same as
/// with it off, and pixel-exact (every pixel with alpha above 0 the same, and alpha 0 wherever
/// the input has it).
#[test]
fn with_the_setting_lossless_webp_stays_on_libwebp_and_pixel_exact() {
    for (name, input) in lossless_fixtures() {
        let output = convert(
            input.clone(),
            ImageFormat::WebP,
            options(Quality::Lossless, true),
        )
        .unwrap();
        let off = convert(
            input.clone(),
            ImageFormat::WebP,
            options(Quality::Lossless, false),
        )
        .unwrap();

        assert_eq!(output, off, "{name}: the setting changed lossless output");

        assert!(
            chunks(&output).contains(&"VP8L".to_string()),
            "{name}: not lossless"
        );
        let (original, decoded) = (decode_rgba(&input), decode_webp(&output));
        assert_eq!(
            (decoded.width, decoded.height),
            (original.width, original.height),
            "{name}"
        );
        let differing = original
            .pixels
            .chunks(4)
            .zip(decoded.pixels.chunks(4))
            .filter(|(a, b)| if a[3] == 0 { b[3] != 0 } else { a != b })
            .count();
        assert_eq!(differing, 0, "{name}");
    }
}
