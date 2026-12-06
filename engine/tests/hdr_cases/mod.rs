//! Shrinking HDR JPEGs (#171): the final tier re-encodes the primary image and the gain map and
//! rebuilds the container, so the output is smaller and still HDR. Checked through the public
//! entry points, with the container read here, not with the engine's reader. `hdr.rs` runs
//! these with the "Pure-Rust JPEG encoder" setting off, `hdr_zenjpeg.rs` with it on (#186).
//!
//! The crate that includes this module must define `const PURE_RUST_JPEG: bool` at its root:
//! every case passes it as [`OptimizeOptions::pure_rust_jpeg`].

use crate::common::{self, contains};
use scrunch_engine::{
    Cancellation, ImageFormat, MetadataPolicy, OptimizeOptions, OptimizeResult, Quality,
    UnchangedReason, convert, optimize, optimize_cancellable, optimize_fast,
};

const XMP_TAG: &[u8] = b"http://ns.adobe.com/xap/1.0/\0";

fn options(quality: Quality, metadata: MetadataPolicy) -> OptimizeOptions {
    OptimizeOptions {
        quality,
        time_budget_ms: None,
        metadata,
        shrink_hdr: true,
        pure_rust_png: false,
        own_png_quantizer: false,
        pure_rust_webp: false,
        pure_rust_jpeg: crate::PURE_RUST_JPEG,
    }
}

/// A `width` × `height` crop of the photo fixture as a high-quality JPEG with no metadata,
/// from the top-left corner at (`x`, `y`).
fn photo_jpeg(x: usize, y: usize, width: usize, height: usize) -> Vec<u8> {
    let photo = common::decode_rgb(&common::fixture("photo.png"));
    let mut rgba = Vec::with_capacity(width * height * 4);
    for row in 0..height {
        for column in 0..width {
            let i = ((row + y) * photo.width + column + x) * 3;
            rgba.extend_from_slice(&photo.pixels[i..i + 3]);
            rgba.push(255);
        }
    }
    let png = common::encode_rgba(width as u32, height as u32, &rgba);
    let lossless = options(Quality::Lossless, MetadataPolicy::default());
    convert(png, ImageFormat::Jpeg, lossless).unwrap()
}

/// The primary image: a 256 × 192 photo.
fn primary() -> Vec<u8> {
    photo_jpeg(800, 600, 256, 192)
}

/// A gain map, a quarter of the primary's size, smooth as gain maps are: a photo crop from a
/// sky-like part of the fixture.
fn gain_map(segments: &[Vec<u8>]) -> Vec<u8> {
    common::jpeg_with_segments(&photo_jpeg(0, 0, 64, 48), segments)
}

fn gain_map_hdrgm_xmp() -> Vec<u8> {
    common::ultra_hdr_gain_map_xmp()
}

/// An Ultra HDR photo with a phone's metadata on the primary.
fn ultra_hdr() -> Vec<u8> {
    let mut segments = common::camera_jpeg_segments();
    // The camera's XMP has a location; Ultra HDR's container XMP is the primary's packet here.
    segments.remove(1);
    common::ultra_hdr(&primary(), &segments, &gain_map(&[]))
}

/// The images an MPF index lists, read here: (offset in the file, size) of each image after
/// the primary, and the primary's size. Offsets count from the index's TIFF header.
fn listed(file: &[u8]) -> (usize, Vec<(usize, usize)>) {
    let header = file.windows(4).position(|w| w == b"MPF\0").unwrap() + 4;
    let tiff = &file[header..];
    let big = tiff.starts_with(b"MM");
    let u16_at = |at: usize| {
        let b = [tiff[at], tiff[at + 1]];
        if big {
            u16::from_be_bytes(b)
        } else {
            u16::from_le_bytes(b)
        }
    };
    let u32_at = |at: usize| {
        let b = tiff[at..at + 4].try_into().unwrap();
        (if big {
            u32::from_be_bytes(b)
        } else {
            u32::from_le_bytes(b)
        }) as usize
    };
    let ifd = u32_at(4);
    let entry = (0..u16_at(ifd))
        .map(|i| ifd + 2 + 12 * usize::from(i))
        .find(|&at| u16_at(at) == 0xB002)
        .unwrap();
    let (count, values) = (u32_at(entry + 4) / 16, u32_at(entry + 8));
    let primary = u32_at(values + 4);
    let others = (1..count)
        .map(|i| {
            let at = values + 16 * i;
            (header + u32_at(at + 8), u32_at(at + 4))
        })
        .collect();
    (primary, others)
}

/// The output's gain map: the image the index lists after the primary, which must run to the
/// end of the file, with the primary's size as listed.
fn gain_map_of(output: &[u8]) -> &[u8] {
    let (primary, others) = listed(output);
    let [(start, size)] = others[..] else {
        panic!("the index lists {} images after the primary", others.len());
    };
    assert_eq!(
        start, primary,
        "the gain map starts right after the primary"
    );
    assert_eq!(start + size, output.len(), "the gain map runs to the end");
    &output[start..]
}

fn shrink(input: &[u8], quality: Quality, metadata: MetadataPolicy) -> OptimizeResult {
    optimize(input.to_vec(), options(quality, metadata)).unwrap()
}

/// The report of a smaller output that is still HDR: changed, and the reason that says so.
fn assert_shrunk_hdr(input: &[u8], result: &OptimizeResult) {
    assert!(
        result.bytes.len() < input.len(),
        "{} {}",
        result.bytes.len(),
        input.len()
    );
    assert!(result.report.changed);
    assert_eq!(result.report.output_size, result.bytes.len() as u64);
    assert_eq!(
        result.report.unchanged_reason,
        Some(UnchangedReason::HdrShrunk)
    );
}

#[test]
fn an_ultra_hdr_photo_gets_smaller_and_keeps_its_gain_map() {
    let input = ultra_hdr();

    let result = shrink(&input, Quality::Balanced, MetadataPolicy::default());

    assert_shrunk_hdr(&input, &result);
    assert!(result.report.score >= scrunch_engine::BALANCED_SCORE);
    let gain_map = gain_map_of(&result.bytes);
    let primary = &result.bytes[..result.bytes.len() - gain_map.len()];
    let length = format!("Item:Length=\"{}\"", gain_map.len());
    assert!(contains(primary, length.as_bytes()));
    assert!(contains(gain_map, &gain_map_hdrgm_xmp()));
    let (decoded, original) = (
        common::decode_rgb(gain_map),
        common::decode_rgb(&self::gain_map(&[])),
    );
    assert_eq!(
        (decoded.width, decoded.height),
        (original.width, original.height)
    );
    let base = common::decode_rgb(primary);
    assert_eq!((base.width, base.height), (256, 192));
}

/// The default policy removes the location and other metadata from the primary as it does in
/// place today; the orientation stays. What it zeroed whole is not copied into the re-encode.
#[test]
fn an_ultra_hdr_photo_loses_its_location_and_keeps_its_orientation() {
    let input = ultra_hdr();

    let result = shrink(&input, Quality::Balanced, MetadataPolicy::default());

    assert_shrunk_hdr(&input, &result);
    assert!(!common::has_gps_exif(&result.bytes));
    assert_eq!(common::exif_orientation(&result.bytes), Some(6));
    assert!(!contains(&result.bytes, b"Shot on an Acme Camera"));
    assert!(!contains(&result.bytes, b"Photoshop 3.0"));
}

/// With every kind of metadata kept, each part's markers come through byte for byte.
#[test]
fn keeping_all_metadata_keeps_every_marker_of_both_images() {
    let input = ultra_hdr();
    let keep_all = MetadataPolicy {
        remove_location: false,
        keep_other: true,
    };

    let result = shrink(&input, Quality::Balanced, keep_all);

    assert_shrunk_hdr(&input, &result);
    let gain_map = gain_map_of(&result.bytes);
    for segment in common::camera_jpeg_segments()
        .into_iter()
        .filter(|s| !contains(s, b"GPSLatitude"))
    {
        assert!(
            contains(&result.bytes, &segment),
            "a camera segment is missing"
        );
    }
    assert!(contains(
        gain_map,
        &common::jpeg_segment(0xE1, &gain_map_hdrgm_xmp())
    ));
}

/// ISO 21496-1: the version-only APP2 stays on the primary and the parameters on the gain map.
#[test]
fn an_iso_gain_map_photo_gets_smaller_and_keeps_both_iso_segments() {
    let parameters = [common::ISO_GAIN_MAP, b"gain map parameters"].concat();
    let gain_map = gain_map(&[common::jpeg_segment(0xE2, &parameters)]);
    let version = common::jpeg_segment(0xE2, common::ISO_GAIN_MAP);
    let input = common::with_mpf(&primary(), std::slice::from_ref(&version), &[&gain_map]);

    let result = shrink(&input, Quality::Balanced, MetadataPolicy::default());

    assert_shrunk_hdr(&input, &result);
    let gain_map = gain_map_of(&result.bytes);
    let primary = &result.bytes[..result.bytes.len() - gain_map.len()];
    assert!(contains(primary, &version));
    assert!(contains(gain_map, &common::jpeg_segment(0xE2, &parameters)));
}

/// The start of an iPhone's maker note (iOS 14 to 17), then an IFD with tags 33 and 48, where
/// the gain map's headroom is.
const APPLE_MAKER_NOTE: &[u8] =
    b"Apple iOS\0\0\x01MM\0\x02\0\x21\0\x0a\0\0\0\x01\0\0\0\x10\0\x30\0\x0a\0\0\0\x01\0\0\0\x18";

/// EXIF (APP1 data, big-endian) with a camera make, the orientation, an EXIF IFD holding the
/// maker note and a GPS IFD with a latitude reference.
fn apple_exif() -> Vec<u8> {
    let mut tiff = b"MM\0\x2a\0\0\0\x08".to_vec();
    let entry = |tag: u16, kind: u16, count: u32, value: [u8; 4]| {
        [
            &tag.to_be_bytes()[..],
            &kind.to_be_bytes(),
            &count.to_be_bytes(),
            &value,
        ]
        .concat()
    };
    // IFD0 at 8: 4 entries; EXIF IFD at 8 + 2 + 48 + 4 = 62; GPS IFD at 62 + 18 = 80;
    // the maker note at 80 + 18 = 98.
    tiff.extend_from_slice(&4u16.to_be_bytes());
    tiff.extend(entry(0x010F, 2, 4, *b"Acm\0"));
    tiff.extend(entry(0x0112, 3, 1, [0, 6, 0, 0]));
    tiff.extend(entry(0x8769, 4, 1, 62u32.to_be_bytes()));
    tiff.extend(entry(0x8825, 4, 1, 80u32.to_be_bytes()));
    tiff.extend_from_slice(&[0; 4]);
    tiff.extend_from_slice(&1u16.to_be_bytes());
    tiff.extend(entry(
        0x927C,
        7,
        APPLE_MAKER_NOTE.len() as u32,
        98u32.to_be_bytes(),
    ));
    tiff.extend_from_slice(&[0; 4]);
    tiff.extend_from_slice(&1u16.to_be_bytes());
    tiff.extend(entry(0x0001, 2, 2, *b"N\0\0\0"));
    tiff.extend_from_slice(&[0; 4]);
    assert_eq!(tiff.len(), 98);
    tiff.extend_from_slice(APPLE_MAKER_NOTE);
    [b"Exif\0\0".as_slice(), &tiff].concat()
}

/// Apple (iOS 14 to 17): the headroom is in the primary's EXIF maker note, which stays, and the
/// gain map's XMP is in Apple's namespace.
#[test]
fn an_apple_gain_map_photo_gets_smaller_and_keeps_its_maker_note() {
    let apple_xmp = br#"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description xmlns:HDRGainMap="http://ns.apple.com/HDRGainMap/1.0/" HDRGainMap:HDRGainMapVersion="65536"/></rdf:RDF></x:xmpmeta>"#;
    let gain_map_xmp = common::jpeg_segment(0xE1, &[XMP_TAG, apple_xmp].concat());
    let gain_map = gain_map(std::slice::from_ref(&gain_map_xmp));
    let exif = common::jpeg_segment(0xE1, &apple_exif());
    let input = common::with_mpf(&primary(), &[exif], &[&gain_map]);
    assert!(common::has_gps_exif(&input));

    let result = shrink(&input, Quality::Balanced, MetadataPolicy::default());

    assert_shrunk_hdr(&input, &result);
    assert!(contains(&result.bytes, APPLE_MAKER_NOTE));
    assert!(!common::has_gps_exif(&result.bytes));
    assert_eq!(common::exif_orientation(&result.bytes), Some(6));
    assert!(contains(gain_map_of(&result.bytes), &gain_map_xmp));
}

/// Lossless: both images are rewritten with the same pixels.
#[test]
fn lossless_rewrites_both_images_with_the_same_pixels() {
    let input = ultra_hdr();

    let result = shrink(&input, Quality::Lossless, MetadataPolicy::default());

    assert_shrunk_hdr(&input, &result);
    assert_eq!(result.report.score, 100.0);
    let gain_map = gain_map_of(&result.bytes);
    let primary = &result.bytes[..result.bytes.len() - gain_map.len()];
    let pixels = |jpeg: &[u8]| common::decode_rgb(jpeg).pixels;
    assert!(pixels(primary) == pixels(&self::primary()));
    assert!(pixels(gain_map) == pixels(&self::gain_map(&[])));
}

/// A file that is not exactly a primary and a gain map, here with bytes after the gain map,
/// comes back as today: the metadata blanked in place, at the same size.
#[test]
fn a_file_that_does_not_split_is_blanked_in_place_as_before() {
    let input = [ultra_hdr().as_slice(), b"trailing bytes"].concat();

    let result = shrink(&input, Quality::Balanced, MetadataPolicy::default());

    assert_eq!(result.bytes.len(), input.len());
    assert!(result.report.changed);
    assert_eq!(result.report.unchanged_reason, Some(UnchangedReason::Hdr));
    assert!(!common::has_gps_exif(&result.bytes));
}

/// With HDR shrinking off ("Shrink HDR images", #171), the final tier blanks the metadata in
/// place, as before #171: the same size, and the reason of a blanked file.
#[test]
fn with_hdr_shrinking_off_the_final_tier_blanks_in_place() {
    let input = ultra_hdr();
    let options = OptimizeOptions {
        shrink_hdr: false,
        pure_rust_png: false,
        own_png_quantizer: false,
        pure_rust_webp: false,
        pure_rust_jpeg: crate::PURE_RUST_JPEG,
        ..options(Quality::Balanced, MetadataPolicy::default())
    };

    let result = optimize(input.clone(), options).unwrap();

    assert_eq!(result.bytes.len(), input.len());
    assert!(result.report.changed);
    assert_eq!(result.report.unchanged_reason, Some(UnchangedReason::Hdr));
    assert!(!common::has_gps_exif(&result.bytes));
}

/// The fast tier does not change: the metadata is blanked in place, at the same size.
#[test]
fn the_fast_tier_still_blanks_in_place() {
    let input = ultra_hdr();

    let result = optimize_fast(input.clone(), MetadataPolicy::default(), false).unwrap();

    assert_eq!(result.bytes.len(), input.len());
    assert_eq!(result.report.unchanged_reason, Some(UnchangedReason::Hdr));
}

/// A cancelled search of an HDR JPEG says it was cancelled, as any other search does (#28): the
/// input unchanged, out of time. Not a blanked file, which the caller no longer wants.
#[test]
fn a_cancelled_search_returns_the_input_unchanged() {
    let input = ultra_hdr();
    let cancellation = Cancellation::new();
    cancellation.cancel();

    let options = options(Quality::Balanced, MetadataPolicy::default());
    let result = optimize_cancellable(input.clone(), options, cancellation).unwrap();

    assert!(result.bytes == input);
    assert!(!result.report.changed);
    assert_eq!(
        result.report.unchanged_reason,
        Some(UnchangedReason::OutOfTime)
    );
}

/// With HDR shrinking off, a cancelled search blanks the metadata in place, as before #171: a
/// cancel has nothing to end.
#[test]
fn with_hdr_shrinking_off_a_cancelled_search_blanks_in_place() {
    let input = ultra_hdr();
    let cancellation = Cancellation::new();
    cancellation.cancel();
    let options = OptimizeOptions {
        shrink_hdr: false,
        pure_rust_png: false,
        own_png_quantizer: false,
        pure_rust_webp: false,
        pure_rust_jpeg: crate::PURE_RUST_JPEG,
        ..options(Quality::Balanced, MetadataPolicy::default())
    };

    let result = optimize_cancellable(input.clone(), options, cancellation).unwrap();

    assert_eq!(result.bytes.len(), input.len());
    assert!(result.report.changed);
    assert_eq!(result.report.unchanged_reason, Some(UnchangedReason::Hdr));
    assert!(!common::has_gps_exif(&result.bytes));
}

/// The primary's ICC profile comes through byte for byte, lossy or lossless: it states the
/// colors of the SDR base image.
#[test]
fn the_primary_keeps_its_icc_profile_byte_for_byte() {
    let profile = moxcms::ColorProfile::new_display_p3().encode().unwrap();
    let icc = common::jpeg_segment(
        0xE2,
        &[b"ICC_PROFILE\0\x01\x01".as_slice(), &profile].concat(),
    );
    let mut segments = common::camera_jpeg_segments();
    segments.remove(1);
    segments.push(icc.clone());
    let input = common::ultra_hdr(&primary(), &segments, &gain_map(&[]));

    for quality in [Quality::Balanced, Quality::Lossless] {
        let result = shrink(&input, quality, MetadataPolicy::default());

        assert_shrunk_hdr(&input, &result);
        let gain_map = gain_map_of(&result.bytes);
        let primary = &result.bytes[..result.bytes.len() - gain_map.len()];
        assert!(
            contains(primary, &icc),
            "{quality:?}: the ICC profile changed"
        );
    }
}
