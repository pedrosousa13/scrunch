//! Fit under in WebP and AVIF (#246): a PNG or JPEG fitted under a byte limit in the format a
//! Convert made, from the original's pixels. These tests read the output with no macOS decoder,
//! so they run on Linux too.

mod common;

use std::sync::Arc;
use std::thread;
use std::time::Duration;

use common::{fixture, is_avif, is_webp};
use scrunch_engine::{
    Cancellation, FitOutcome, FitResult, ImageFormat, MetadataPolicy, OptimizeOptions, convert,
    fit_under_as,
};

const FORMATS: [ImageFormat; 2] = [ImageFormat::WebP, ImageFormat::Avif];

/// A photo JPEG, 1600 × 1066, and a photo PNG, 1920 × 1440.
fn photos() -> [(&'static str, Vec<u8>); 2] {
    [
        ("sky.jpg", fixture("photos/sky.jpg")),
        ("photo.png", fixture("photo.png")),
    ]
}

fn fit(input: &[u8], format: ImageFormat, max_bytes: u64) -> FitResult {
    fit_under_as(
        input.to_vec(),
        format,
        max_bytes,
        OptimizeOptions::default(),
        Cancellation::new(),
    )
    .unwrap()
}

fn is_format(bytes: &[u8], format: ImageFormat) -> bool {
    match format {
        ImageFormat::WebP => is_webp(bytes),
        ImageFormat::Avif => is_avif(bytes),
        _ => unreachable!(),
    }
}

/// The width and height of a WebP, from image-webp, or of an AVIF, from its `ispe` property.
fn size(bytes: &[u8]) -> (u32, u32) {
    if is_webp(bytes) {
        let decoder = image_webp::WebPDecoder::new(std::io::Cursor::new(bytes)).unwrap();
        return decoder.dimensions();
    }
    // `ispe` is a full box: version and flags, then the width and the height.
    let at = bytes.windows(4).position(|w| w == b"ispe").unwrap() + 8;
    let u32_at = |at: usize| u32::from_be_bytes(bytes[at..at + 4].try_into().unwrap());
    (u32_at(at), u32_at(at + 4))
}

fn input_size(bytes: &[u8]) -> (u32, u32) {
    let decoded = common::decode_rgb(bytes);
    (decoded.width as u32, decoded.height as u32)
}

#[test]
fn a_photo_fits_under_a_limit_below_its_convert_result_at_full_size() {
    for (name, photo) in photos() {
        for format in FORMATS {
            let converted = convert(photo.clone(), format, OptimizeOptions::default()).unwrap();
            let limit = converted.len() as u64 * 7 / 10;

            let result = fit(&photo, format, limit);

            assert_eq!(
                result.outcome,
                FitOutcome::Fitted { downscaled: false },
                "{name} {format:?}"
            );
            assert!(
                result.bytes.len() as u64 <= limit,
                "{name} {format:?}: {} bytes over {limit}",
                result.bytes.len()
            );
            assert!(is_format(&result.bytes, format), "{name} {format:?}");
            assert_eq!(size(&result.bytes), input_size(&photo), "{name} {format:?}");
        }
    }
}

/// 15 KB is far below the lowest quality at full size for either photo, in either format.
#[test]
fn a_limit_the_lowest_quality_cannot_meet_gives_a_smaller_size_with_the_aspect_ratio_kept() {
    let limit = 15_000;
    for (name, photo) in photos() {
        let (width, height) = input_size(&photo);
        for format in FORMATS {
            let result = fit(&photo, format, limit);

            assert_eq!(
                result.outcome,
                FitOutcome::Fitted { downscaled: true },
                "{name} {format:?}"
            );
            assert!(result.bytes.len() as u64 <= limit, "{name} {format:?}");
            assert!(is_format(&result.bytes, format), "{name} {format:?}");
            let (w, h) = size(&result.bytes);
            assert!(w < width && h < height, "{name} {format:?}: {w} × {h}");
            let ratio = f64::from(w) / f64::from(h);
            let original = f64::from(width) / f64::from(height);
            assert!(
                (ratio - original).abs() < 0.02,
                "{name} {format:?}: {w} × {h}"
            );
        }
    }
}

#[test]
fn a_limit_no_size_can_meet_does_not_fit_and_the_input_stays() {
    let photo = fixture("photos/sky.jpg");
    for format in FORMATS {
        let result = fit(&photo, format, 100);

        assert_eq!(result.outcome, FitOutcome::DoesNotFit, "{format:?}");
        assert_eq!(result.bytes, photo, "{format:?}");
    }
}

#[test]
fn a_cancelled_fit_returns_the_input() {
    let photo = fixture("photos/sky.jpg");
    for format in FORMATS {
        let cancellation = Cancellation::new();
        cancellation.cancel();

        let result = fit_under_as(
            photo.clone(),
            format,
            10_000,
            OptimizeOptions::default(),
            cancellation,
        )
        .unwrap();

        assert_eq!(result.outcome, FitOutcome::Cancelled, "{format:?}");
        assert_eq!(result.bytes, photo, "{format:?}");
    }
}

/// `photo.png`'s pixels in a PNG with `profile`, EXIF with an orientation of 6 and a GPS
/// position, and `xmp`.
fn photo_with_metadata(profile: &[u8], xmp: &[u8]) -> Vec<u8> {
    let photo = common::decode_rgb(&fixture("photo.png"));
    let mut info = png::Info::with_size(photo.width as u32, photo.height as u32);
    info.color_type = png::ColorType::Rgb;
    info.bit_depth = png::BitDepth::Eight;
    info.icc_profile = Some(profile.to_vec().into());
    info.exif_metadata = Some(common::camera_exif(Some(6)).into());
    let mut png = Vec::new();
    {
        let encoder = png::Encoder::with_info(&mut png, info).unwrap();
        let mut writer = encoder.write_header().unwrap();
        writer.write_image_data(&photo.pixels).unwrap();
    }
    let text = [b"XML:com.adobe.xmp\0\0\0\0\0".as_slice(), xmp].concat();
    common::png_with_chunks(&png, &[common::png_chunk(b"iTXt", &text)])
}

/// The EXIF tags of a WebP, or of an AVIF's Exif item, found by its TIFF header: kamadak-exif
/// does not read AVIF.
fn exif_tags(bytes: &[u8]) -> Vec<exif::Tag> {
    if is_webp(bytes) {
        return common::exif_tags(bytes);
    }
    let Some(at) = bytes.windows(4).position(|w| w == b"II\x2a\0") else {
        return Vec::new();
    };
    let exif = exif::Reader::new().read_raw(bytes[at..].to_vec()).unwrap();
    exif.fields().map(|f| f.tag).collect()
}

/// As Convert's output does: the color profile, the EXIF and XMP the policy keeps (here all but
/// the location), and the pixels turned upright. At full size and at a smaller one.
#[test]
fn a_fitted_webp_or_avif_keeps_the_color_profile_and_the_metadata_the_policy_keeps() {
    let packet = common::xmp(false);
    // Encoded once: the profile's header holds the time it was made.
    let profile = moxcms::ColorProfile::new_display_p3().encode().unwrap();
    let input = photo_with_metadata(&profile, &packet);
    let options = OptimizeOptions {
        metadata: MetadataPolicy {
            remove_location: true,
            keep_other: true,
        },
        ..Default::default()
    };
    for format in FORMATS {
        let converted = convert(input.clone(), format, options.clone()).unwrap();
        for (limit, downscaled) in [(converted.len() as u64 * 7 / 10, false), (15_000, true)] {
            let result = fit_under_as(
                input.clone(),
                format,
                limit,
                options.clone(),
                Cancellation::new(),
            )
            .unwrap();

            let at = format!("{format:?} under {limit}");
            assert_eq!(result.outcome, FitOutcome::Fitted { downscaled }, "{at}");
            let output = &result.bytes;
            assert!(output.len() as u64 <= limit, "{at}");
            assert!(common::contains(output, &profile), "{at}: no color profile");
            assert!(common::contains(output, &packet), "{at}: no XMP");
            let tags = exif_tags(output);
            assert!(tags.contains(&exif::Tag::Make), "{at}: {tags:?}");
            assert!(
                tags.iter().all(|t| t.context() != exif::Context::Gps),
                "{at}: {tags:?}"
            );
            // Upright: the 1920 × 1440 photo stands on its side.
            let (w, h) = size(output);
            assert!(w < h, "{at}: {w} × {h}");
            if !downscaled {
                assert_eq!((w, h), (1440, 1920), "{at}");
            }
        }
    }
}

/// #246: a cancel that lands while the search runs, its first step (the result as Convert makes
/// it) among them, gives "cancelled" and the input, never an error. 100 bytes fits no size, so
/// the search runs far longer than the longest wait here; nothing is timed.
#[test]
fn a_fit_cancelled_while_it_runs_returns_the_input() {
    let photo = fixture("photos/sky.jpg");
    for format in FORMATS {
        for wait_us in [200, 500, 1_000, 2_000, 5_000, 10_000, 20_000, 50_000] {
            let cancellation = Cancellation::new();
            let search = {
                let (photo, cancellation) = (photo.clone(), Arc::clone(&cancellation));
                let options = OptimizeOptions::default();
                thread::spawn(move || fit_under_as(photo, format, 100, options, cancellation))
            };
            thread::sleep(Duration::from_micros(wait_us));
            cancellation.cancel();

            let result = search.join().unwrap();

            let at = format!("{format:?} cancelled after {wait_us} µs");
            let result = result.unwrap_or_else(|e| panic!("{at}: {e:?}"));
            assert_eq!(result.outcome, FitOutcome::Cancelled, "{at}");
            assert_eq!(result.bytes, photo, "{at}");
        }
    }
}

/// An HDR image does not fit, as in its own format: WebP and AVIF would flatten it. A limit a
/// smaller size of the same pixels meets.
#[test]
fn an_hdr_image_does_not_fit_and_the_input_stays() {
    let gain_map = common::gain_map_jpeg(&fixture("photos/sky.jpg"), &fixture("photos/sky.jpg"));
    let pq = common::png_with_chunks(&fixture("photo.png"), &[common::cicp_chunk(16)]);
    for (name, hdr) in [("gain map JPEG", gain_map), ("PQ PNG", pq)] {
        for format in FORMATS {
            let result = fit(&hdr, format, 15_000);

            assert_eq!(result.outcome, FitOutcome::DoesNotFit, "{name} {format:?}");
            assert_eq!(result.bytes, hdr, "{name} {format:?}");
        }
    }
}
