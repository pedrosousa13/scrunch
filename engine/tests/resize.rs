//! Downscaling a result from the capsule (#116): the engine resizes the image, then optimizes the
//! smaller image at the preset, in the input's format, keeping its color profile and its EXIF
//! orientation.
mod common;

use moxcms::ColorProfile;
use scrunch_engine::{
    CropRect, EngineError, ImageFormat, MetadataPolicy, OptimizeOptions, Quality, Resize,
    ShownSize, convert, optimize_resized, shown_size,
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

/// Each side at `percent`, uncropped.
fn scale(percent: u8) -> Resize {
    Resize {
        crop: None,
        percent,
        max_side: None,
    }
}

/// Uncropped and at full scale, with the longest side at most `max_side` (#119).
fn capped(max_side: u32) -> Resize {
    Resize {
        crop: None,
        percent: 100,
        max_side: Some(max_side),
    }
}

fn crop(x: u32, y: u32, width: u32, height: u32, percent: u8) -> Resize {
    Resize {
        crop: Some(CropRect {
            x,
            y,
            width,
            height,
        }),
        percent,
        max_side: None,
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

    let resized = optimize_resized(input, scale(50), options(Quality::Balanced)).unwrap();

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

    let resized = optimize_resized(input, scale(50), options(Quality::Balanced)).unwrap();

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

    let resized = optimize_resized(input, scale(30), options(Quality::Lossless)).unwrap();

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

/// Cropping (#118): the part the crop keeps, at the preset, in the input's format.
#[test]
fn a_png_cropped_keeps_only_the_pixels_inside_the_crop() {
    let input = photo_png(&[]);
    let source = common::decode_rgb(&input);

    let cropped = optimize_resized(
        input,
        crop(10, 20, 100, 50, 100),
        options(Quality::Lossless),
    )
    .unwrap();

    assert!(cropped.bytes.starts_with(b"\x89PNG"));
    assert_eq!((cropped.width, cropped.height), (100, 50));
    let decoded = common::decode_rgb(&cropped.bytes);
    assert_eq!((decoded.width, decoded.height), (100, 50));
    for y in 0..50 {
        let row = &decoded.pixels[y * 100 * 3..(y + 1) * 100 * 3];
        let from = ((y + 20) * 256 + 10) * 3;
        assert_eq!(row, &source.pixels[from..from + 100 * 3], "row {y}");
    }
}

#[test]
fn a_jpeg_cropped_comes_out_at_the_size_of_the_crop() {
    let input = convert(
        photo_png(&[]),
        ImageFormat::Jpeg,
        options(Quality::Lossless),
    )
    .unwrap();

    let cropped =
        optimize_resized(input, crop(0, 6, 256, 144, 100), options(Quality::Balanced)).unwrap();

    assert!(cropped.bytes.starts_with(&[0xFF, 0xD8]));
    assert_eq!((cropped.width, cropped.height), (256, 144));
    let decoded = common::decode_rgb(&cropped.bytes);
    assert_eq!((decoded.width, decoded.height), (256, 144));
}

/// The scale is a share of the crop's size, not of the image's.
#[test]
fn a_crop_and_a_scale_give_the_scaled_size_of_the_crop() {
    let cropped = optimize_resized(
        photo_png(&[]),
        crop(32, 0, 192, 192, 50),
        options(Quality::Balanced),
    )
    .unwrap();

    assert_eq!((cropped.width, cropped.height), (96, 96));
    let decoded = common::decode_rgb(&cropped.bytes);
    assert_eq!((decoded.width, decoded.height), (96, 96));
}

#[test]
fn a_crop_outside_the_image_is_refused() {
    for resize in [
        crop(200, 0, 100, 100, 100),
        crop(0, 0, 256, 193, 100),
        crop(0, 0, 0, 10, 100),
    ] {
        let result = optimize_resized(photo_png(&[]), resize, options(Quality::Balanced));

        assert!(
            matches!(result, Err(EngineError::CannotResize { .. })),
            "{resize:?}: {result:?}"
        );
    }
}

/// The crop is in the image as it shows. Stored sideways (orientation 6, a quarter turn
/// clockwise), the stored pixels it keeps are another rectangle, and the orientation stays.
#[test]
fn a_crop_of_an_image_stored_sideways_is_in_the_image_as_it_shows() {
    // Stored 40 × 20, so it shows 20 × 40; each pixel's color says where it is stored.
    let (width, height) = (40, 20);
    let rgba: Vec<u8> = (0..width * height)
        .flat_map(|i| [(i % width * 6) as u8, (i / width * 12) as u8, 0, 255])
        .collect();
    let exif = common::png_chunk(b"eXIf", &common::camera_exif(Some(6)));
    let input = common::png_with_chunks(
        &common::encode_rgba(width as u32, height as u32, &rgba),
        &[exif],
    );

    // As it shows: 10 across, 20 down, from 5 across and 10 down.
    let cropped =
        optimize_resized(input, crop(5, 10, 10, 20, 100), options(Quality::Lossless)).unwrap();

    assert_eq!((cropped.width, cropped.height), (10, 20));
    assert_eq!(common::exif_orientation(&cropped.bytes), Some(6));
    // Stored: 20 across from 10, 10 down from 5.
    let decoded = common::decode_rgba(&cropped.bytes);
    assert_eq!((decoded.width, decoded.height), (20, 10));
    for y in 0..10 {
        for x in 0..20 {
            let i = (y * 20 + x) * 4;
            let expected = [((x + 10) * 6) as u8, ((y + 5) * 12) as u8, 0, 255];
            assert_eq!(decoded.pixels[i..i + 4], expected, "pixel {x}, {y}");
        }
    }
}

#[test]
fn a_jpeg_stored_sideways_is_cropped_in_the_image_as_it_shows() {
    let exif = common::png_chunk(b"eXIf", &common::camera_exif(Some(8)));
    let input = convert(
        photo_png(&[exif]),
        ImageFormat::Jpeg,
        options(Quality::Lossless),
    )
    .unwrap();
    assert_eq!(common::exif_orientation(&input), Some(8));

    // It shows 192 × 256: the crop is 192 wide and 108 high, as it shows.
    let cropped = optimize_resized(
        input,
        crop(0, 74, 192, 108, 100),
        options(Quality::Balanced),
    )
    .unwrap();

    assert_eq!((cropped.width, cropped.height), (192, 108));
    let decoded = common::decode_rgb(&cropped.bytes);
    assert_eq!((decoded.width, decoded.height), (108, 192));
    assert_eq!(common::exif_orientation(&cropped.bytes), Some(8));
}

/// The size a crop is worked out from: the image as it shows.
#[test]
fn the_shown_size_of_an_image_stored_sideways_has_its_sides_swapped() {
    let exif = common::png_chunk(b"eXIf", &common::camera_exif(Some(6)));
    let png = photo_png(&[exif]);
    let jpeg = convert(png.clone(), ImageFormat::Jpeg, options(Quality::Lossless)).unwrap();

    let sideways = ShownSize {
        width: 192,
        height: 256,
    };
    assert_eq!(shown_size(png).unwrap(), sideways);
    assert_eq!(shown_size(jpeg).unwrap(), sideways);
    assert_eq!(
        shown_size(photo_png(&[])).unwrap(),
        ShownSize {
            width: 256,
            height: 192
        }
    );
}

/// The issue's example (#118), end to end: a 1920 × 1200 image cropped to 16:9 keeps
/// 1920 × 1080, with 60 pixels gone from the top and from the bottom.
#[test]
fn a_1920_by_1200_png_cropped_to_16_by_9_comes_out_1920_by_1080() {
    let rgba: Vec<u8> = [40, 120, 200, 255].repeat(1920 * 1200);
    let input = common::encode_rgba(1920, 1200, &rgba);

    let cropped = optimize_resized(
        input,
        crop(0, 60, 1920, 1080, 100),
        options(Quality::Lossless),
    )
    .unwrap();

    assert!(cropped.bytes.starts_with(b"\x89PNG"));
    assert_eq!((cropped.width, cropped.height), (1920, 1080));
    let decoded = common::decode_rgba(&cropped.bytes);
    assert_eq!((decoded.width, decoded.height), (1920, 1080));
}

/// Maximum size (#119): the 2880 × 1800 screenshot fixture capped at 2560 keeps its aspect ratio.
#[test]
fn the_2880_by_1800_screenshot_capped_at_2560_comes_out_2560_by_1600() {
    let input = common::fixture("screenshot.png");

    let resized = optimize_resized(input, capped(2560), options(Quality::Lossless)).unwrap();

    assert_eq!((resized.width, resized.height), (2560, 1600));
    let decoded = common::decode_rgba(&resized.bytes);
    assert_eq!((decoded.width, decoded.height), (2560, 1600));
}

/// An image at or under the maximum size is never upscaled.
#[test]
fn an_image_under_the_maximum_size_keeps_its_size() {
    let rgba: Vec<u8> = [40, 120, 200, 255].repeat(1000 * 800);
    let input = common::encode_rgba(1000, 800, &rgba);

    let resized = optimize_resized(input, capped(2560), options(Quality::Lossless)).unwrap();

    assert_eq!((resized.width, resized.height), (1000, 800));
    let decoded = common::decode_rgba(&resized.bytes);
    assert_eq!((decoded.width, decoded.height), (1000, 800));
    assert!(!resized.transparent);
}

/// The app promises a capped image as a JPEG only when it is opaque (#119).
#[test]
fn a_resized_png_with_a_transparent_pixel_says_so() {
    let mut rgba: Vec<u8> = [40, 120, 200, 255].repeat(64 * 64);
    rgba[3] = 0;
    let input = common::encode_rgba(64, 64, &rgba);

    let resized = optimize_resized(input, capped(32), options(Quality::Lossless)).unwrap();

    assert_eq!((resized.width, resized.height), (32, 32));
    assert!(resized.transparent);
}

/// A portrait photo stored sideways (orientation 6) is capped on its longest side as it shows,
/// its height, and keeps its orientation.
#[test]
fn a_jpeg_stored_sideways_is_capped_on_its_upright_longest_side() {
    let exif = common::png_chunk(b"eXIf", &common::camera_exif(Some(6)));
    let input = convert(
        photo_png(&[exif]),
        ImageFormat::Jpeg,
        options(Quality::Lossless),
    )
    .unwrap();
    assert_eq!(
        shown_size(input.clone()).unwrap(),
        ShownSize {
            width: 192,
            height: 256
        }
    );

    let resized = optimize_resized(input, capped(128), options(Quality::Balanced)).unwrap();

    assert_eq!((resized.width, resized.height), (96, 128));
    let decoded = common::decode_rgb(&resized.bytes);
    assert_eq!((decoded.width, decoded.height), (128, 96));
    assert_eq!(common::exif_orientation(&resized.bytes), Some(6));
    assert!(!resized.transparent);
}
