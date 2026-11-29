mod common;

use common::{decode_rgb, fixture, ssimulacra2};
use scrunch_engine::{EngineError, ImageFormat, OptimizeOptions, Quality, convert, is_opaque};

fn options(quality: Quality) -> OptimizeOptions {
    OptimizeOptions {
        quality,
        time_budget_ms: None,
    }
}

/// The ICC profile in a JPEG's APP2 segments, in order (one segment holds at most 64 KB).
fn jpeg_icc(bytes: &[u8]) -> Option<Vec<u8>> {
    let mut parts = Vec::new();
    let mut at = 2;
    while at + 4 <= bytes.len() && bytes[at] == 0xFF && bytes[at + 1] != 0xDA {
        let len = usize::from(u16::from_be_bytes([bytes[at + 2], bytes[at + 3]]));
        let data = &bytes[at + 4..at + 2 + len];
        if bytes[at + 1] == 0xE2 && data.starts_with(b"ICC_PROFILE\0") {
            parts.push((data[12], data[14..].to_vec()));
        }
        at += 2 + len;
    }
    parts.sort_by_key(|(seq, _)| *seq);
    (!parts.is_empty()).then(|| parts.into_iter().flat_map(|(_, p)| p).collect())
}

fn png_icc(bytes: &[u8]) -> Option<Vec<u8>> {
    let reader = png::Decoder::new(std::io::Cursor::new(bytes))
        .read_info()
        .unwrap();
    reader.info().icc_profile.as_ref().map(|p| p.to_vec())
}

#[test]
fn an_opaque_png_becomes_a_jpeg_that_meets_the_quality_target() {
    let input = fixture("photo.png");

    let output = convert(input.clone(), ImageFormat::Jpeg, options(Quality::Balanced)).unwrap();

    assert!(output.starts_with(&[0xFF, 0xD8, 0xFF]));
    let (before, after) = (decode_rgb(&input), decode_rgb(&output));
    assert_eq!((after.width, after.height), (before.width, before.height));
    // A different SSIMULACRA2 implementation from the engine's: allow a little disagreement.
    assert!(ssimulacra2(&before, &after) >= 83.0);
}

#[test]
fn a_jpeg_becomes_a_png_with_the_same_pixels_at_lossless() {
    let input = fixture("photo-12mp.jpg");

    let output = convert(input.clone(), ImageFormat::Png, options(Quality::Lossless)).unwrap();

    assert!(output.starts_with(b"\x89PNG"));
    assert_eq!(decode_rgb(&output).pixels, decode_rgb(&input).pixels);
}

#[test]
fn the_color_profile_survives_both_ways() {
    let p3_jpeg = fixture("photo-12mp.jpg");
    let p3 = jpeg_icc(&p3_jpeg).expect("the fixture is Display P3");

    let png = convert(p3_jpeg, ImageFormat::Png, options(Quality::Lossless)).unwrap();
    assert_eq!(png_icc(&png).as_ref(), Some(&p3));

    let jpeg = convert(png, ImageFormat::Jpeg, options(Quality::Smallest)).unwrap();
    assert_eq!(jpeg_icc(&jpeg).as_ref(), Some(&p3));
}

#[test]
fn a_png_with_transparency_is_not_made_into_a_jpeg() {
    let mut out = Vec::new();
    {
        let mut encoder = png::Encoder::new(&mut out, 2, 1);
        encoder.set_color(png::ColorType::Rgba);
        let mut writer = encoder.write_header().unwrap();
        writer
            .write_image_data(&[255, 0, 0, 255, 0, 0, 0, 0])
            .unwrap();
    }

    let result = convert(out, ImageFormat::Jpeg, options(Quality::Balanced));

    assert!(matches!(result, Err(EngineError::CannotConvert { .. })));
}

#[test]
fn converting_to_the_same_format_optimizes() {
    let input = fixture("photo.png");

    let output = convert(input.clone(), ImageFormat::Png, options(Quality::Lossless)).unwrap();

    assert!(output.len() < input.len());
    assert_eq!(decode_rgb(&output).pixels, decode_rgb(&input).pixels);
}

/// A stand-in ICC profile: only the header's colour space field (bytes 16 to 19) matters here.
fn icc_with_space(space: &[u8; 4]) -> Vec<u8> {
    let mut profile = vec![0u8; 132];
    profile[16..20].copy_from_slice(space);
    profile
}

/// The number of components in the JPEG's frame header: 1 for grayscale, 3 for colour.
fn jpeg_components(bytes: &[u8]) -> u8 {
    let at = bytes
        .windows(2)
        .position(|w| w[0] == 0xFF && matches!(w[1], 0xC0..=0xC2))
        .expect("a frame header");
    bytes[at + 9]
}

fn png_with(color: png::ColorType, pixels: &[u8], width: u32, icc: Option<Vec<u8>>) -> Vec<u8> {
    let mut info = png::Info::with_size(width, 1);
    info.color_type = color;
    info.bit_depth = png::BitDepth::Eight;
    info.icc_profile = icc.map(Into::into);
    let mut out = Vec::new();
    {
        let encoder = png::Encoder::with_info(&mut out, info).unwrap();
        let mut writer = encoder.write_header().unwrap();
        writer.write_image_data(pixels).unwrap();
    }
    out
}

#[test]
fn a_gray_profile_stays_with_gray_pixels_both_ways() {
    let gray = icc_with_space(b"GRAY");
    let input = png_with(
        png::ColorType::Grayscale,
        &[0, 64, 128, 255],
        4,
        Some(gray.clone()),
    );

    let jpeg = convert(input, ImageFormat::Jpeg, options(Quality::Lossless)).unwrap();
    assert_eq!(jpeg_components(&jpeg), 1);
    assert_eq!(jpeg_icc(&jpeg).as_ref(), Some(&gray));

    let png = convert(jpeg, ImageFormat::Png, options(Quality::Lossless)).unwrap();
    let reader = png::Decoder::new(std::io::Cursor::new(&png))
        .read_info()
        .unwrap();
    assert_eq!(reader.info().color_type, png::ColorType::Grayscale);
    assert_eq!(png_icc(&png).as_ref(), Some(&gray));
}

#[test]
fn a_gray_profile_on_colour_pixels_is_dropped() {
    let input = png_with(
        png::ColorType::Rgb,
        &[255, 0, 0, 0, 255, 0],
        2,
        Some(icc_with_space(b"GRAY")),
    );

    let jpeg = convert(input, ImageFormat::Jpeg, options(Quality::Lossless)).unwrap();

    assert_eq!(jpeg_components(&jpeg), 3);
    assert_eq!(jpeg_icc(&jpeg), None);
}

#[test]
fn opacity_is_reported_without_converting() {
    let transparent = png_with(png::ColorType::Rgba, &[255, 0, 0, 255, 0, 0, 0, 0], 2, None);
    let opaque_rgba = png_with(
        png::ColorType::Rgba,
        &[255, 0, 0, 255, 0, 0, 0, 255],
        2,
        None,
    );

    assert!(!is_opaque(transparent).unwrap());
    assert!(is_opaque(opaque_rgba).unwrap());
    assert!(is_opaque(fixture("photo.png")).unwrap());
    assert!(is_opaque(fixture("photo-12mp.jpg")).unwrap());
    assert!(is_opaque(b"not an image".to_vec()).is_err());
}
