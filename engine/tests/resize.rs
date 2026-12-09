//! Downscaling a result from the capsule (#116): the engine resizes the image, then optimizes the
//! smaller image at the preset, in the input's format, keeping its color profile and its EXIF
//! orientation.
mod common;

use moxcms::ColorProfile;
use scrunch_engine::{
    ImageFormat, MetadataPolicy, OptimizeOptions, Quality, Resize, convert, optimize_resized,
};

fn options(quality: Quality) -> OptimizeOptions {
    OptimizeOptions {
        quality,
        time_budget_ms: None,
        metadata: MetadataPolicy::default(),
        shrink_hdr: true,
        pure_rust_png: false,
        own_png_quantizer: false,
        pure_rust_webp: false,
        pure_rust_jpeg: false,
    }
}

/// A 256 × 192 crop of the photo fixture as a PNG, with `chunks` (an iCCP, an eXIf) added.
fn photo_png(chunks: &[Vec<u8>]) -> Vec<u8> {
    let photo = common::decode_rgb(&common::fixture("photo.png"));
    let (width, height) = (256, 192);
    let mut rgba = Vec::with_capacity(width * height * 4);
    for y in 0..height {
        for x in 0..width {
            let i = ((y + 600) * photo.width + x + 800) * 3;
            rgba.extend_from_slice(&photo.pixels[i..i + 3]);
            rgba.push(255);
        }
    }
    common::png_with_chunks(
        &common::encode_rgba(width as u32, height as u32, &rgba),
        chunks,
    )
}

/// Made once per test: the encoded profile holds the time it was made, so two encodes a second
/// apart differ.
fn display_p3() -> Vec<u8> {
    ColorProfile::new_display_p3().encode().unwrap()
}

/// An iCCP chunk: the profile name, a null, the compression method (0), the zlib stream.
fn iccp(profile: &[u8]) -> Vec<u8> {
    let compressed = miniz_oxide::deflate::compress_to_vec_zlib(profile, 6);
    common::png_chunk(b"iCCP", &[b"P3\0\0".as_slice(), &compressed].concat())
}

/// The embedded ICC profile, read with the png crate or zune-jpeg, not the engine.
fn icc(bytes: &[u8]) -> Option<Vec<u8>> {
    if bytes.starts_with(b"\x89PNG") {
        let reader = png::Decoder::new(std::io::Cursor::new(bytes))
            .read_info()
            .unwrap();
        return reader.info().icc_profile.as_ref().map(|p| p.to_vec());
    }
    let mut decoder =
        zune_jpeg::JpegDecoder::new(zune_jpeg::zune_core::bytestream::ZCursor::new(bytes));
    decoder.decode_headers().unwrap();
    decoder.icc_profile()
}

#[test]
fn a_png_resized_to_half_has_half_its_width_and_height_and_keeps_its_color_profile() {
    let profile = display_p3();
    let input = photo_png(&[iccp(&profile)]);

    let resized = optimize_resized(
        input,
        Resize::Scale { percent: 50 },
        options(Quality::Balanced),
    )
    .unwrap();

    assert!(resized.bytes.starts_with(b"\x89PNG"));
    let decoded = common::decode_rgb(&resized.bytes);
    assert_eq!((decoded.width, decoded.height), (128, 96));
    assert_eq!((resized.width, resized.height), (128, 96));
    assert_eq!(icc(&resized.bytes), Some(profile));
}

/// A phone photo stored sideways: the stored pixels are resized, the orientation stays, and the
/// size reported is the size the image shows at, upright.
#[test]
fn a_jpeg_resized_to_half_keeps_its_color_profile_and_orientation() {
    let exif = common::png_chunk(b"eXIf", &common::camera_exif(Some(6)));
    let profile = display_p3();
    let png = photo_png(&[iccp(&profile), exif]);
    let input = convert(png, ImageFormat::Jpeg, options(Quality::Lossless)).unwrap();
    assert_eq!(common::exif_orientation(&input), Some(6));

    let resized = optimize_resized(
        input,
        Resize::Scale { percent: 50 },
        options(Quality::Balanced),
    )
    .unwrap();

    assert!(resized.bytes.starts_with(&[0xFF, 0xD8]));
    let decoded = common::decode_rgb(&resized.bytes);
    assert_eq!((decoded.width, decoded.height), (128, 96));
    assert_eq!((resized.width, resized.height), (96, 128));
    assert_eq!(icc(&resized.bytes), Some(profile));
    assert_eq!(common::exif_orientation(&resized.bytes), Some(6));
}

/// Lanczos keeps a flat color flat: no ringing, no darkened edges, no color from transparent
/// pixels bleeding in.
#[test]
fn a_flat_color_stays_the_same_color_when_resized() {
    let (width, height) = (90, 60);
    let rgba: Vec<u8> = (0..width * height)
        .flat_map(|i| {
            if i % width < 30 {
                [0, 0, 0, 0]
            } else {
                [200, 40, 90, 255]
            }
        })
        .collect();
    let input = common::encode_rgba(width as u32, height as u32, &rgba);

    let resized = optimize_resized(
        input,
        Resize::Scale { percent: 30 },
        options(Quality::Lossless),
    )
    .unwrap();

    assert_eq!((resized.width, resized.height), (27, 18));
    let decoded = common::decode_rgba(&resized.bytes);
    for (i, pixel) in decoded.pixels.chunks(4).enumerate() {
        if pixel[3] == 255 {
            assert_eq!(pixel[..3], [200, 40, 90], "pixel {i}");
        }
    }
    // The opaque part, right of the transparent band, is opaque.
    assert_eq!(decoded.pixels[(27 - 1) * 4 + 3], 255);
}
