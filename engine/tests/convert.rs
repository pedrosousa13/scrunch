mod common;

use common::{decode_rgb, fixture, jpeg_is_progressive, ssimulacra2};
use scrunch_engine::{
    BALANCED_SCORE, EngineError, ImageFormat, MetadataPolicy, OptimizeOptions, Quality, convert,
};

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
    assert!(ssimulacra2(&before, &after) >= BALANCED_SCORE - 2.0);
}

/// The fallback when the budget is spent is the full encode, as with no budget, at any size up
/// to 6K: only a larger image can get the faster encode (#10).
#[test]
fn a_png_up_to_6k_out_of_time_converts_to_the_full_fallback_jpeg() {
    let input = fixture("photo.png");
    let spent = OptimizeOptions {
        time_budget_ms: Some(0),
        ..options(Quality::Balanced)
    };

    let output = convert(input.clone(), ImageFormat::Jpeg, spent).unwrap();

    let unlimited = convert(input, ImageFormat::Jpeg, options(Quality::Lossless)).unwrap();
    assert!(output == unlimited);
    assert!(jpeg_is_progressive(&output));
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

/// A 16 × 8 PNG, red on the left and blue on the right, with a camera's EXIF that says to show it
/// turned 90° clockwise (orientation 6): upright, it is 8 × 16, red on top and blue below.
fn rotated_photo_png() -> Vec<u8> {
    rotated_photo_png_with(None)
}

fn rotated_photo_png_with(icc: Option<Vec<u8>>) -> Vec<u8> {
    let pixels: Vec<u8> = (0..16 * 8)
        .flat_map(|i| if i % 16 < 8 { [255, 0, 0] } else { [0, 0, 255] })
        .collect();
    let mut info = png::Info::with_size(16, 8);
    info.color_type = png::ColorType::Rgb;
    info.bit_depth = png::BitDepth::Eight;
    info.icc_profile = icc.map(Into::into);
    info.exif_metadata = Some(common::camera_exif(Some(6)).into());
    let mut out = Vec::new();
    {
        let encoder = png::Encoder::with_info(&mut out, info).unwrap();
        let mut writer = encoder.write_header().unwrap();
        writer.write_image_data(&pixels).unwrap();
    }
    out
}

fn red(p: &[u8]) -> bool {
    p[0] > 200 && p[2] < 60
}

fn blue(p: &[u8]) -> bool {
    p[2] > 200 && p[0] < 60
}

/// WebP and AVIF viewers do not all apply an EXIF orientation (AVIF's ignore it), so the pixels
/// are turned upright and the EXIF orientation, when carried, says 1.
#[test]
#[cfg_attr(not(target_os = "macos"), ignore = "needs sips, which is macOS-only")]
fn a_rotated_photo_is_upright_in_webp_and_avif() {
    for format in [ImageFormat::WebP, ImageFormat::Avif] {
        let output = convert(rotated_photo_png(), format, options(Quality::Lossless)).unwrap();

        let image = decode_rgb(&output);
        assert_eq!((image.width, image.height), (8, 16), "{format:?}");
        let pixel = |x: usize, y: usize| &image.pixels[(y * 8 + x) * 3..][..3];
        assert!(red(pixel(4, 2)) && blue(pixel(4, 13)), "{format:?}");
        assert!(
            matches!(common::exif_orientation(&output), None | Some(1)),
            "{format:?}"
        );
    }
    // From a JPEG too, whose EXIF is in an APP1 segment.
    let jpeg = convert(
        rotated_photo_png(),
        ImageFormat::Jpeg,
        options(Quality::Lossless),
    )
    .unwrap();
    assert_eq!(common::exif_orientation(&jpeg), Some(6));
    let webp = convert(jpeg, ImageFormat::WebP, options(Quality::Lossless)).unwrap();
    let image = decode_rgb(&webp);
    assert_eq!((image.width, image.height), (8, 16));
}

/// A 16 × 8 PNG in four quadrants, red, green, blue and white (top left, top right, bottom left,
/// bottom right), with an EXIF orientation in the given entry type (3 is SHORT, as the standard
/// says; 4 is LONG).
fn quadrants_png(orientation: u16, kind: u16) -> Vec<u8> {
    let pixels: Vec<u8> = (0..16 * 8)
        .flat_map(|i| match (i % 16 < 8, i / 16 < 4) {
            (true, true) => [255, 0, 0],
            (false, true) => [0, 255, 0],
            (true, false) => [0, 0, 255],
            (false, false) => [255, 255, 255],
        })
        .collect();
    let mut exif = common::camera_exif(Some(orientation));
    // The orientation is the first IFD's second entry, after the make; its type follows its tag.
    let kind_at = 8 + 2 + 12 + 2;
    assert_eq!(&exif[kind_at - 2..kind_at], &0x0112u16.to_le_bytes());
    exif[kind_at..kind_at + 2].copy_from_slice(&kind.to_le_bytes());
    let mut info = png::Info::with_size(16, 8);
    info.color_type = png::ColorType::Rgb;
    info.bit_depth = png::BitDepth::Eight;
    info.exif_metadata = Some(exif.into());
    let mut out = Vec::new();
    {
        let encoder = png::Encoder::with_info(&mut out, info).unwrap();
        let mut writer = encoder.write_header().unwrap();
        writer.write_image_data(&pixels).unwrap();
    }
    out
}

/// The colors of an image's four quadrants, top left, top right, bottom left, bottom right, as
/// letters: r, g, b and w.
fn quadrant_colors(image: &common::Rgb) -> String {
    let (w, h) = (image.width, image.height);
    [
        (w / 4, h / 4),
        (3 * w / 4, h / 4),
        (w / 4, 3 * h / 4),
        (3 * w / 4, 3 * h / 4),
    ]
    .iter()
    .map(|&(x, y)| match &image.pixels[(y * w + x) * 3..][..3] {
        p if p.iter().all(|&c| c > 200) => 'w',
        p if red(p) => 'r',
        p if blue(p) => 'b',
        p if p[1] > 200 => 'g',
        p => panic!("unexpected color {p:?}"),
    })
    .collect()
}

/// Every orientation is turned upright. The expected quadrants follow the EXIF standard's
/// description of each orientation, with the stored image "rg/bw".
#[test]
#[cfg_attr(not(target_os = "macos"), ignore = "needs sips, which is macOS-only")]
fn every_orientation_is_turned_upright_in_webp_and_avif() {
    let upright = [
        (2, "grwb"),
        (3, "wbgr"),
        (4, "bwrg"),
        (5, "rbgw"),
        (6, "brwg"),
        (7, "wgbr"),
        (8, "gwrb"),
    ];
    for format in [ImageFormat::WebP, ImageFormat::Avif] {
        for (orientation, expected) in upright {
            let input = quadrants_png(orientation, 3);

            let output = convert(input, format, options(Quality::Lossless)).unwrap();

            let image = decode_rgb(&output);
            let size = if orientation >= 5 { (8, 16) } else { (16, 8) };
            let what = format!("{format:?}, orientation {orientation}");
            assert_eq!((image.width, image.height), size, "{what}");
            assert_eq!(quadrant_colors(&image), expected, "{what}");
        }
    }
}

/// An orientation stored as a LONG, not the SHORT the standard says, is not read, so the pixels
/// stay as they are; the EXIF that goes with them must not say to turn them.
#[test]
#[cfg_attr(not(target_os = "macos"), ignore = "needs sips, which is macOS-only")]
fn an_orientation_that_is_not_a_short_does_not_turn_the_pixels_twice() {
    let keep_other = OptimizeOptions {
        metadata: MetadataPolicy {
            remove_location: true,
            keep_other: true,
        },
        ..options(Quality::Lossless)
    };
    let output = convert(quadrants_png(6, 4), ImageFormat::WebP, keep_other).unwrap();

    assert!(common::exif_tags(&output).contains(&exif::Tag::Make));
    assert!(matches!(common::exif_orientation(&output), None | Some(1)));
    let image = decode_rgb(&output);
    assert_eq!((image.width, image.height), (16, 8));
    assert_eq!(quadrant_colors(&image), "rgbw");
}

/// The TIFF of an AVIF's Exif item, found by its header: kamadak-exif does not read AVIF.
fn avif_exif(avif: &[u8]) -> Option<Vec<exif::Tag>> {
    let at = avif.windows(4).position(|w| w == b"II\x2a\0")?;
    let exif = exif::Reader::new().read_raw(avif[at..].to_vec()).ok()?;
    Some(exif.fields().map(|f| f.tag).collect())
}

#[test]
fn webp_and_avif_carry_the_exif_the_policy_keeps() {
    let keep_other = OptimizeOptions {
        metadata: MetadataPolicy {
            remove_location: true,
            keep_other: true,
        },
        ..options(Quality::Lossless)
    };
    // With a color profile too, which goes in the same files.
    let icc = icc_with_space(b"RGB ");
    let input = rotated_photo_png_with(Some(icc.clone()));
    let webp = convert(input.clone(), ImageFormat::WebP, keep_other.clone()).unwrap();
    let avif = convert(input, ImageFormat::Avif, keep_other).unwrap();

    let webp_tags = common::exif_tags(&webp);
    let avif_tags = avif_exif(&avif).unwrap();
    for tags in [&webp_tags, &avif_tags] {
        assert!(tags.contains(&exif::Tag::Make), "{tags:?}");
        assert!(
            tags.iter().all(|t| t.context() != exif::Context::Gps),
            "{tags:?}"
        );
    }
    assert_eq!(common::exif_orientation(&webp), Some(1));
    assert!(!common::contains(&avif, &1234u32.to_le_bytes()));
    assert!(common::contains(&webp, &icc) && common::contains(&avif, &icc));

    // By default only the orientation is kept, and the pixels are upright: no EXIF is left.
    let webp = convert(
        rotated_photo_png(),
        ImageFormat::WebP,
        options(Quality::Lossless),
    )
    .unwrap();
    let avif = convert(
        rotated_photo_png(),
        ImageFormat::Avif,
        options(Quality::Lossless),
    )
    .unwrap();
    assert!(common::exif_tags(&webp).is_empty());
    assert_eq!(avif_exif(&avif), None);
}

/// A WebP's chunks after the RIFF header: each name and its data.
fn webp_chunks(webp: &[u8]) -> Vec<([u8; 4], Vec<u8>)> {
    assert_eq!(&webp[..4], b"RIFF");
    assert_eq!(&webp[8..12], b"WEBP");
    let mut chunks = Vec::new();
    let mut at = 12;
    while at + 8 <= webp.len() {
        let name: [u8; 4] = webp[at..at + 4].try_into().unwrap();
        let size = u32::from_le_bytes(webp[at + 4..at + 8].try_into().unwrap()) as usize;
        chunks.push((name, webp[at + 8..at + 8 + size].to_vec()));
        at += 8 + size + size % 2;
    }
    assert_eq!(at, webp.len());
    chunks
}

/// The WebP's chunk names, in order.
fn webp_chunk_names(webp: &[u8]) -> Vec<String> {
    webp_chunks(webp)
        .iter()
        .map(|(name, _)| String::from_utf8_lossy(name).into_owned())
        .collect()
}

/// The VP8X flag for an XMP chunk.
const WEBP_XMP_FLAG: u8 = 0x04;

/// The XMP chunk's data and whether the VP8X header says it is there.
fn webp_xmp(webp: &[u8]) -> (Option<Vec<u8>>, bool) {
    let chunks = webp_chunks(webp);
    let flagged = chunks
        .iter()
        .find(|(name, _)| name == b"VP8X")
        .is_some_and(|(_, data)| data[0] & WEBP_XMP_FLAG != 0);
    let xmp = chunks.into_iter().find(|(name, _)| name == b"XMP ");
    (xmp.map(|(_, data)| data), flagged)
}

/// A PNG with an XMP packet in an iTXt chunk, as ImageIO writes one.
fn png_with_xmp(xmp: &[u8]) -> Vec<u8> {
    let text = [b"XML:com.adobe.xmp\0\0\0\0\0".as_slice(), xmp].concat();
    common::png_with_chunks(&rotated_photo_png(), &[common::png_chunk(b"iTXt", &text)])
}

fn keeping(remove_location: bool, keep_other: bool) -> OptimizeOptions {
    OptimizeOptions {
        metadata: MetadataPolicy {
            remove_location,
            keep_other,
        },
        ..options(Quality::Lossless)
    }
}

/// With other metadata kept, a WebP carries the XMP in an "XMP " chunk after the image data and
/// the EXIF, flagged in the VP8X header, as the WebP container specification lays it out.
#[test]
fn webp_carries_the_xmp_the_policy_keeps() {
    let packet = common::xmp(false);
    let webp = convert(
        png_with_xmp(&packet),
        ImageFormat::WebP,
        keeping(true, true),
    )
    .unwrap();

    let names = webp_chunk_names(&webp);
    assert_eq!(names.first().map(String::as_str), Some("VP8X"), "{names:?}");
    assert_eq!(&names[names.len() - 2..], ["EXIF", "XMP "], "{names:?}");
    assert_eq!(webp_xmp(&webp), (Some(packet.clone()), true));
    assert!(common::exif_tags(&webp).contains(&exif::Tag::Make));

    // From a JPEG too.
    let jpeg = convert(
        rotated_photo_png(),
        ImageFormat::Jpeg,
        options(Quality::Lossless),
    )
    .unwrap();
    let segment = [b"http://ns.adobe.com/xap/1.0/\0".as_slice(), &packet].concat();
    let jpeg = common::jpeg_with_segments(&jpeg, &[common::jpeg_segment(0xE1, &segment)]);
    let webp = convert(jpeg, ImageFormat::WebP, keeping(true, true)).unwrap();
    assert_eq!(webp_xmp(&webp), (Some(packet), true));
}

/// XMP with a location goes with **Remove location**, as it does from a JPEG; it stays when the
/// location is kept too. By default, no XMP is kept.
#[test]
fn webp_drops_xmp_as_the_policy_says() {
    let located = common::xmp(true);
    let webp = convert(
        png_with_xmp(&located),
        ImageFormat::WebP,
        keeping(true, true),
    )
    .unwrap();
    assert_eq!(webp_xmp(&webp), (None, false));
    assert!(!common::contains(&webp, b"GPS"));

    let webp = convert(
        png_with_xmp(&located),
        ImageFormat::WebP,
        keeping(false, true),
    )
    .unwrap();
    assert_eq!(webp_xmp(&webp), (Some(located), true));

    let webp = convert(
        png_with_xmp(&common::xmp(false)),
        ImageFormat::WebP,
        options(Quality::Lossless),
    )
    .unwrap();
    assert_eq!(webp_xmp(&webp), (None, false));
}

/// The pixels of a WebP are turned upright, so an orientation in its XMP says 1 too, as the
/// EXIF's does: ImageIO writes the EXIF's orientation into the XMP it makes.
#[test]
fn the_xmp_orientation_is_upright_in_webp() {
    for (stored, upright) in [
        (
            r#"<rdf:Description xmlns:tiff="http://ns.adobe.com/tiff/1.0/" tiff:Orientation="6"/>"#,
            r#"<rdf:Description xmlns:tiff="http://ns.adobe.com/tiff/1.0/" tiff:Orientation="1"/>"#,
        ),
        (
            "<tiff:Orientation>6</tiff:Orientation><tiff:Make>6</tiff:Make>",
            "<tiff:Orientation>1</tiff:Orientation><tiff:Make>6</tiff:Make>",
        ),
    ] {
        let webp = convert(
            png_with_xmp(stored.as_bytes()),
            ImageFormat::WebP,
            keeping(false, true),
        )
        .unwrap();

        assert_eq!(webp_xmp(&webp).0.as_deref(), Some(upright.as_bytes()));
    }
}

/// The boxes from `at` to `end` of an ISO base media file: name, start of its data, end.
fn iso_boxes(data: &[u8], mut at: usize, end: usize) -> Vec<([u8; 4], usize, usize)> {
    let mut boxes = Vec::new();
    while at < end {
        let size = u32::from_be_bytes(data[at..at + 4].try_into().unwrap()) as usize;
        boxes.push((data[at + 4..at + 8].try_into().unwrap(), at + 8, at + size));
        at += size;
    }
    assert_eq!(at, end);
    boxes
}

/// An AVIF's XMP item, as the HEIF specification lays it out: an item of type "mime" with the
/// content type "application/rdf+xml" in `iinf`, its bytes where `iloc` says, and a "cdsc"
/// reference in `iref` from it to the primary item, which it describes.
fn avif_xmp(avif: &[u8]) -> Option<Vec<u8>> {
    let top = iso_boxes(avif, 0, avif.len());
    let &(_, meta_at, meta_end) = top.iter().find(|(name, ..)| name == b"meta").unwrap();
    // `meta` is a full box: version and flags first.
    let children = iso_boxes(avif, meta_at + 4, meta_end);
    let child = |name: &[u8; 4]| children.iter().find(|(n, ..)| n == name).copied();
    let u16_at = |at: usize| u16::from_be_bytes(avif[at..at + 2].try_into().unwrap());
    let u32_at = |at: usize| u32::from_be_bytes(avif[at..at + 4].try_into().unwrap());
    let primary = u16_at(child(b"pitm").unwrap().1 + 4);

    let (_, iinf_at, iinf_end) = child(b"iinf").unwrap();
    let xmp_id = iso_boxes(avif, iinf_at + 6, iinf_end)
        .into_iter()
        .find_map(|(_, at, end)| {
            // infe version 2: ID, protection index, item type, name, content type.
            let entry = &avif[at..end];
            let content = b"\0application/rdf+xml\0";
            (entry[0] == 2 && &entry[8..12] == b"mime" && entry[12..].starts_with(content))
                .then(|| u16_at(at + 4))
        })?;

    let (_, iref_at, iref_end) = child(b"iref").unwrap();
    let described = iso_boxes(avif, iref_at + 4, iref_end)
        .into_iter()
        .any(|(name, at, _)| {
            &name == b"cdsc"
                && u16_at(at) == xmp_id
                && u16_at(at + 2) == 1
                && u16_at(at + 4) == primary
        });
    assert!(described, "the XMP item does not describe the primary item");

    let (_, iloc_at, _) = child(b"iloc").unwrap();
    assert_eq!(&avif[iloc_at..iloc_at + 6], &[0, 0, 0, 0, 0x44, 0]);
    let mut at = iloc_at + 8;
    for _ in 0..u16_at(iloc_at + 6) {
        let (id, extents) = (u16_at(at), u16_at(at + 4));
        if id == xmp_id {
            assert_eq!(extents, 1);
            let (offset, length) = (u32_at(at + 6) as usize, u32_at(at + 10) as usize);
            return Some(avif[offset..offset + length].to_vec());
        }
        at += 6 + 8 * usize::from(extents);
    }
    panic!("the XMP item has no location");
}

/// The AVIF still reads as an AVIF, its image data where it was: the primary item's AV1 data is
/// that of the same image written with no XMP.
fn assert_same_image(avif: &[u8], without_xmp: &[u8]) {
    let read = |bytes: &[u8]| avif_parse::read_avif(&mut std::io::Cursor::new(bytes)).unwrap();
    assert_eq!(
        read(avif).primary_item.to_vec(),
        read(without_xmp).primary_item.to_vec()
    );
}

/// With other metadata kept, an AVIF carries the XMP as an XMP item that describes the image,
/// from a PNG and from a JPEG, with the color profile and the EXIF; as WebP does.
#[test]
fn avif_carries_the_xmp_the_policy_keeps() {
    let packet = common::xmp(false);
    let input = png_with_xmp(&packet);
    let avif = convert(input.clone(), ImageFormat::Avif, keeping(true, true)).unwrap();

    assert_eq!(avif_xmp(&avif), Some(packet.clone()));
    assert!(avif_exif(&avif).unwrap().contains(&exif::Tag::Make));
    let without = convert(input, ImageFormat::Avif, keeping(true, false)).unwrap();
    assert_same_image(&avif, &without);

    // With a color profile too, which adds a property to the primary item.
    let icc = icc_with_space(b"RGB ");
    let text = [b"XML:com.adobe.xmp\0\0\0\0\0".as_slice(), &packet].concat();
    let profiled = common::png_with_chunks(
        &rotated_photo_png_with(Some(icc.clone())),
        &[common::png_chunk(b"iTXt", &text)],
    );
    let avif = convert(profiled, ImageFormat::Avif, keeping(true, true)).unwrap();
    assert_eq!(avif_xmp(&avif), Some(packet.clone()));
    assert!(common::contains(&avif, &icc));

    // From a JPEG.
    let jpeg = convert(
        rotated_photo_png(),
        ImageFormat::Jpeg,
        options(Quality::Lossless),
    )
    .unwrap();
    let segment = [b"http://ns.adobe.com/xap/1.0/\0".as_slice(), &packet].concat();
    let jpeg = common::jpeg_with_segments(&jpeg, &[common::jpeg_segment(0xE1, &segment)]);
    let avif = convert(jpeg, ImageFormat::Avif, keeping(true, true)).unwrap();
    assert_eq!(avif_xmp(&avif), Some(packet));
}

/// XMP with a location goes with **Remove location**, and stays when the location is kept too.
/// By default, no XMP is kept. As for WebP.
#[test]
fn avif_drops_xmp_as_the_policy_says() {
    let located = common::xmp(true);
    let avif = convert(
        png_with_xmp(&located),
        ImageFormat::Avif,
        keeping(true, true),
    )
    .unwrap();
    assert_eq!(avif_xmp(&avif), None);
    assert!(!common::contains(&avif, b"GPS"));

    let avif = convert(
        png_with_xmp(&located),
        ImageFormat::Avif,
        keeping(false, true),
    )
    .unwrap();
    assert_eq!(avif_xmp(&avif), Some(located));

    let avif = convert(
        png_with_xmp(&common::xmp(false)),
        ImageFormat::Avif,
        options(Quality::Lossless),
    )
    .unwrap();
    assert_eq!(avif_xmp(&avif), None);
}

/// The pixels of an AVIF are turned upright, so an orientation in its XMP says 1, as in WebP.
#[test]
fn the_xmp_orientation_is_upright_in_avif() {
    let stored =
        r#"<rdf:Description xmlns:tiff="http://ns.adobe.com/tiff/1.0/" tiff:Orientation="6"/>"#;
    let upright =
        r#"<rdf:Description xmlns:tiff="http://ns.adobe.com/tiff/1.0/" tiff:Orientation="1"/>"#;
    let avif = convert(
        png_with_xmp(stored.as_bytes()),
        ImageFormat::Avif,
        keeping(false, true),
    )
    .unwrap();

    assert_eq!(avif_xmp(&avif).as_deref(), Some(upright.as_bytes()));
}
