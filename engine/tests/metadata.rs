//! What the output keeps of the input's metadata (#10), through the public entry points, checked
//! with kamadak-exif rather than the engine; and how HDR images are kept as they are.
mod common;

use common::{contains, exif_orientation, exif_tags, has_gps_exif};
use scrunch_engine::{
    EngineError, ImageFormat, MetadataPolicy, OptimizeOptions, Quality, UnchangedReason, convert,
    optimize, optimize_fast,
};

fn options(quality: Quality, metadata: MetadataPolicy) -> OptimizeOptions {
    OptimizeOptions {
        quality,
        time_budget_ms: None,
        metadata,
        shrink_hdr: true,
        pure_rust_png: false,
        own_png_quantizer: false,
        pure_rust_webp: false,
        pure_rust_jpeg: false,
    }
}

fn policy(remove_location: bool, keep_other: bool) -> MetadataPolicy {
    MetadataPolicy {
        remove_location,
        keep_other,
    }
}

/// A 256 × 192 crop of the photo fixture, as a PNG with no metadata.
fn photo_png() -> Vec<u8> {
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
    common::encode_rgba(width as u32, height as u32, &rgba)
}

/// The photo crop as a JPEG at quality 95, with no metadata.
fn photo_jpeg() -> Vec<u8> {
    let options = options(Quality::Lossless, MetadataPolicy::default());
    convert(photo_png(), ImageFormat::Jpeg, options).unwrap()
}

/// The photo with a phone's metadata: EXIF with orientation 6 and a GPS position, XMP with a
/// GPS position, IPTC and a comment.
fn camera_jpeg() -> Vec<u8> {
    common::jpeg_with_segments(&photo_jpeg(), &common::camera_jpeg_segments())
}

fn camera_png() -> Vec<u8> {
    common::png_with_chunks(&photo_png(), &common::camera_png_chunks())
}

/// Everything from the start of scan on: the compressed image.
fn scan(jpeg: &[u8]) -> &[u8] {
    let at = jpeg.windows(2).position(|w| w == [0xFF, 0xDA]).unwrap();
    &jpeg[at..]
}

/// No GPS tag, and not a trace of the XMP position or the camera's other metadata.
fn assert_only_orientation(output: &[u8], what: &str) {
    assert_eq!(exif_tags(output), [exif::Tag::Orientation], "{what}");
    assert_eq!(exif_orientation(output), Some(6), "{what}");
    for gone in [&b"GPS"[..], b"Acme", b"Photoshop"] {
        assert!(!contains(output, gone), "{what}");
    }
}

#[test]
fn every_optimization_removes_the_location_and_other_metadata_by_default() {
    let (jpeg, png) = (camera_jpeg(), camera_png());
    for quality in [Quality::Lossless, Quality::Balanced, Quality::Smallest] {
        let options = options(quality, MetadataPolicy::default());
        for (name, input) in [("JPEG", &jpeg), ("PNG", &png)] {
            let result = optimize(input.clone(), options.clone()).unwrap();
            assert!(result.report.changed, "{name} {quality:?}");
            assert_only_orientation(&result.bytes, &format!("{name} {quality:?}"));
        }
    }
    for (name, input) in [("JPEG", &jpeg), ("PNG", &png)] {
        let result = optimize_fast(input.clone(), MetadataPolicy::default(), false).unwrap();
        assert!(result.report.changed, "fast {name}");
        assert_only_orientation(&result.bytes, &format!("fast {name}"));
    }
}

/// JPEG has no lossless re-encode (#30), so at Lossless and in the fast tier the output is the
/// input with its metadata segments removed: the image data is the same.
#[test]
fn a_jpeg_that_is_not_re_encoded_keeps_its_image_data() {
    let input = camera_jpeg();

    let lossless = optimize(
        input.clone(),
        options(Quality::Lossless, MetadataPolicy::default()),
    )
    .unwrap();
    let fast = optimize_fast(input.clone(), MetadataPolicy::default(), false).unwrap();

    for result in [lossless, fast] {
        assert_eq!(scan(&result.bytes), scan(&input));
        assert_eq!(result.report.score, 100.0);
        assert_eq!(result.report.output_size, result.bytes.len() as u64);
    }
}

#[test]
fn each_setting_keeps_exactly_what_it_says() {
    for (name, input) in [("JPEG", camera_jpeg()), ("PNG", camera_png())] {
        for quality in [Quality::Lossless, Quality::Balanced] {
            let what = format!("{name} {quality:?}");
            let location = optimize(input.clone(), options(quality, policy(false, false)))
                .unwrap()
                .bytes;
            let tags = exif_tags(&location);
            assert!(tags.contains(&exif::Tag::GPSLatitude), "{what}");
            assert!(!tags.contains(&exif::Tag::Make), "{what}");
            assert_eq!(exif_orientation(&location), Some(6), "{what}");

            let other = optimize(input.clone(), options(quality, policy(true, true)))
                .unwrap()
                .bytes;
            let tags = exif_tags(&other);
            assert!(!has_gps_exif(&other), "{what}");
            assert!(!contains(&other, b"GPS"), "{what}");
            assert!(tags.contains(&exif::Tag::Make), "{what}");
            assert!(tags.contains(&exif::Tag::DateTimeOriginal), "{what}");
            // A comment without GPS stays, in a PNG text chunk or a JPEG comment.
            assert!(contains(&other, b"Shot on an Acme Camera"), "{what}");
        }
    }
}

/// With other metadata kept, the GPS data is blanked where it is, so the file does not get
/// smaller; it is still a result, not the input.
#[test]
fn removing_only_the_location_is_a_result_even_when_nothing_is_smaller() {
    let input = common::jpeg_with_segments(
        &photo_jpeg(),
        &[common::jpeg_segment(
            0xE1,
            &[b"Exif\0\0".as_slice(), &common::camera_exif(Some(6))].concat(),
        )],
    );

    let result = optimize(
        input.clone(),
        options(Quality::Lossless, policy(true, true)),
    )
    .unwrap();

    assert!(result.report.changed);
    assert_eq!(result.report.unchanged_reason, None);
    assert!(!has_gps_exif(&result.bytes));
    assert!(exif_tags(&result.bytes).contains(&exif::Tag::Make));
}

#[test]
fn a_png_that_is_already_minimal_still_loses_its_metadata() {
    let minimal = optimize(
        photo_png(),
        options(Quality::Lossless, MetadataPolicy::default()),
    )
    .unwrap()
    .bytes;
    let input = common::png_with_chunks(&minimal, &common::camera_png_chunks());

    let result = optimize(input, options(Quality::Lossless, MetadataPolicy::default())).unwrap();

    assert!(result.report.changed);
    assert_only_orientation(&result.bytes, "minimal PNG");
}

#[test]
fn converting_removes_the_location_and_other_metadata_by_default() {
    let options = options(Quality::Balanced, MetadataPolicy::default());
    for (name, input) in [("JPEG", camera_jpeg()), ("PNG", camera_png())] {
        for format in [
            ImageFormat::Png,
            ImageFormat::Jpeg,
            ImageFormat::WebP,
            ImageFormat::Avif,
        ] {
            let output = convert(input.clone(), format, options.clone()).unwrap();
            let what = format!("{name} to {format:?}");
            assert!(!has_gps_exif(&output), "{what}");
            for gone in [&b"GPS"[..], b"Acme", b"Photoshop"] {
                assert!(!contains(&output, gone), "{what}");
            }
            if matches!(format, ImageFormat::Png | ImageFormat::Jpeg) {
                assert_eq!(exif_orientation(&output), Some(6), "{what}");
            }
        }
    }
}

#[test]
fn converting_keeps_the_location_when_asked() {
    let options = options(Quality::Balanced, policy(false, false));

    let jpeg = convert(camera_png(), ImageFormat::Jpeg, options.clone()).unwrap();
    let png = convert(camera_jpeg(), ImageFormat::Png, options).unwrap();

    assert!(has_gps_exif(&jpeg));
    assert!(has_gps_exif(&png));
}

/// An Ultra HDR photo: the final tier re-encodes the primary image and the gain map and rebuilds
/// the container (#171); the fast tier blanks the metadata where it is, so the file keeps its
/// size and every offset. Either way the metadata the policy removes goes.
#[test]
fn a_gain_map_jpeg_loses_the_metadata_the_policy_removes() {
    let photo = common::jpeg_with_segments(&photo_jpeg(), &common::camera_jpeg_segments());
    let input = common::gain_map_jpeg(&photo, &photo_jpeg());

    for quality in [Quality::Lossless, Quality::Balanced, Quality::Smallest] {
        let result = optimize(input.clone(), options(quality, MetadataPolicy::default())).unwrap();
        // At Lossless the images, the engine's own output, are already as small as a rewrite
        // makes them: the metadata is blanked in place, at the same size.
        let reason = if quality == Quality::Lossless {
            assert_eq!(result.bytes.len(), input.len());
            UnchangedReason::Hdr
        } else {
            assert!(result.bytes.len() < input.len(), "{quality:?}");
            UnchangedReason::HdrShrunk
        };
        assert!(!has_gps_exif(&result.bytes), "{quality:?}");
        // Other metadata is off by default: the EXIF make ("Acme", NUL-ended) and the comment
        // go, the orientation stays. The XMP keeps its creator tool: XMP loses only its
        // location, as the gain map's own metadata can be in it.
        assert!(!contains(&result.bytes, b"Acme\0"), "{quality:?}");
        assert!(!contains(&result.bytes, b"Shot on"), "{quality:?}");
        assert_eq!(exif_orientation(&result.bytes), Some(6), "{quality:?}");
        assert!(result.report.changed);
        assert_eq!(result.report.unchanged_reason, Some(reason), "{quality:?}");
    }
    let fast = optimize_fast(input.clone(), MetadataPolicy::default(), false).unwrap();
    assert_eq!(fast.bytes.len(), input.len());
    assert!(!has_gps_exif(&fast.bytes));
    assert_eq!(fast.report.unchanged_reason, Some(UnchangedReason::Hdr));

    let run = |policy| {
        optimize(input.clone(), options(Quality::Balanced, policy))
            .unwrap()
            .bytes
    };
    let other = run(policy(true, true));
    assert!(!has_gps_exif(&other));
    assert!(exif_tags(&other).contains(&exif::Tag::Make));
    let location = run(policy(false, false));
    assert!(location.len() < input.len());
    assert!(has_gps_exif(&location));
    assert!(!contains(&location, b"Acme\0"));
    let kept = run(policy(false, true));
    assert!(kept.len() < input.len());
    assert!(has_gps_exif(&kept));
    assert!(contains(&kept, b"Shot on"));

    let kept_fast = optimize_fast(input.clone(), policy(false, true), false).unwrap();
    assert_eq!(kept_fast.bytes, input);
    assert!(!kept_fast.report.changed);
    assert_eq!(
        kept_fast.report.unchanged_reason,
        Some(UnchangedReason::Hdr)
    );

    for format in [ImageFormat::Png, ImageFormat::WebP, ImageFormat::Avif] {
        let result = convert(
            input.clone(),
            format,
            options(Quality::Balanced, MetadataPolicy::default()),
        );
        assert!(
            matches!(&result, Err(EngineError::CannotConvert { reason }) if reason.contains("HDR")),
            "{format:?}: {result:?}"
        );
    }
}

/// A camera photo with a preview after it, listed in a Multi-Picture Format index: not HDR.
/// The output is the primary image alone, without the index and the preview, whose metadata
/// would otherwise go along.
#[test]
fn a_camera_preview_goes_with_the_metadata() {
    let preview = common::jpeg_with_segments(&photo_jpeg(), &common::camera_jpeg_segments());
    let input = common::preview_jpeg(&camera_jpeg(), &preview);

    for quality in [Quality::Lossless, Quality::Balanced] {
        let result = optimize(input.clone(), options(quality, MetadataPolicy::default())).unwrap();
        assert!(result.report.changed, "{quality:?}");
        assert_eq!(result.report.unchanged_reason, None);
        assert_only_orientation(&result.bytes, &format!("{quality:?}"));
        assert!(!contains(&result.bytes, b"MPF\0"), "{quality:?}");
        assert_eq!(common::decode_rgb(&result.bytes).width, 256);
        assert_eq!(
            result
                .bytes
                .windows(2)
                .filter(|w| *w == [0xFF, 0xD8])
                .count(),
            1,
            "{quality:?}: one image"
        );
    }
}

/// zune-jpeg reads TEM and RSTn before the scan as segments with a length; the metadata after
/// them still goes.
#[test]
fn markers_before_the_scan_do_not_hide_the_location() {
    let mut segments = vec![vec![0xFF, 0x01, 0x00, 0x02], vec![0xFF, 0xD0, 0x00, 0x02]];
    segments.extend(common::camera_jpeg_segments());
    let input = common::jpeg_with_segments(&photo_jpeg(), &segments);

    let fast = optimize_fast(input.clone(), MetadataPolicy::default(), false).unwrap();
    let balanced = optimize(input, options(Quality::Balanced, MetadataPolicy::default())).unwrap();

    for result in [fast, balanced] {
        assert!(result.report.changed);
        assert_only_orientation(&result.bytes, "TEM and RST");
    }
}

/// When the metadata cannot be found, the input is not passed on with it.
#[test]
fn a_jpeg_whose_segments_cannot_be_read_is_refused_rather_than_passed_on() {
    // A segment whose length runs past the end of the file.
    let input = common::jpeg_with_segments(&camera_jpeg(), &[vec![0xFF, 0xE1, 0xFF, 0xF0]]);

    assert!(optimize_fast(input.clone(), MetadataPolicy::default(), false).is_err());
    assert!(
        optimize(
            input.clone(),
            options(Quality::Lossless, policy(true, true))
        )
        .is_err()
    );
    assert!(
        convert(
            input,
            ImageFormat::Png,
            options(Quality::Lossless, MetadataPolicy::default())
        )
        .is_err()
    );
}

/// A 16-bit PQ PNG: a smooth ramp over the whole 16-bit range, with a cICP chunk for BT.2020 PQ.
fn pq_png() -> Vec<u8> {
    let (width, height) = (64u32, 16u32);
    let mut samples = Vec::new();
    for _ in 0..height {
        for x in 0..width {
            let v = (x * 65535 / (width - 1)) as u16;
            for c in [v, v / 2, 65535 - v] {
                samples.extend_from_slice(&c.to_be_bytes());
            }
        }
    }
    let mut out = Vec::new();
    {
        let mut encoder = png::Encoder::new(&mut out, width, height);
        encoder.set_color(png::ColorType::Rgb);
        encoder.set_depth(png::BitDepth::Sixteen);
        encoder.set_compression(png::Compression::NoCompression);
        let mut writer = encoder.write_header().unwrap();
        writer.write_image_data(&samples).unwrap();
    }
    common::png_with_chunks(&out, &[common::cicp_chunk(16)])
}

/// The PNG's samples as RGBA at its bit depth, and its cICP chunk.
fn samples_and_cicp(png: &[u8]) -> (Vec<u8>, Option<Vec<u8>>) {
    let mut decoder = png::Decoder::new(std::io::Cursor::new(png));
    decoder.set_transformations(png::Transformations::EXPAND | png::Transformations::ALPHA);
    let mut reader = decoder.read_info().unwrap();
    let mut buf = vec![0; reader.output_buffer_size().unwrap()];
    let info = reader.next_frame(&mut buf).unwrap();
    buf.truncate(info.buffer_size());
    let cicp = reader.info().coding_independent_code_points.map(|c| {
        vec![
            c.color_primaries,
            c.transfer_function,
            c.matrix_coefficients,
            u8::from(c.is_video_full_range_image),
        ]
    });
    (buf, cicp)
}

/// An 8-bit PQ PNG, which the palette search would otherwise quantize, and a 16-bit one.
#[test]
fn an_hdr_png_stays_lossless_and_is_not_converted() {
    let eight_bit = common::png_with_chunks(&photo_png(), &[common::cicp_chunk(16)]);
    for input in [eight_bit, pq_png()] {
        for quality in [Quality::Balanced, Quality::Smallest] {
            let result =
                optimize(input.clone(), options(quality, MetadataPolicy::default())).unwrap();
            assert!(result.report.changed, "{quality:?}");
            assert_eq!(result.report.score, 100.0, "{quality:?}");
            assert_eq!(samples_and_cicp(&result.bytes), samples_and_cicp(&input));
        }
    }
    let input = pq_png();
    for format in [ImageFormat::Jpeg, ImageFormat::WebP, ImageFormat::Avif] {
        let result = convert(
            input.clone(),
            format,
            options(Quality::Balanced, MetadataPolicy::default()),
        );
        assert!(
            matches!(&result, Err(EngineError::CannotConvert { reason }) if reason.contains("HDR")),
            "{format:?}: {result:?}"
        );
    }
}

/// The photo crop as an RGB PNG with `profile` in an iCCP chunk.
fn png_with_profile(profile: &[u8]) -> Vec<u8> {
    let rgba = common::decode_rgba(&photo_png());
    let rgb: Vec<u8> = rgba
        .pixels
        .chunks(4)
        .flat_map(|p| [p[0], p[1], p[2]])
        .collect();
    let mut info = png::Info::with_size(rgba.width as u32, rgba.height as u32);
    info.color_type = png::ColorType::Rgb;
    info.bit_depth = png::BitDepth::Eight;
    info.icc_profile = Some(profile.to_vec().into());
    let mut out = Vec::new();
    {
        let encoder = png::Encoder::with_info(&mut out, info).unwrap();
        encoder
            .write_header()
            .unwrap()
            .write_image_data(&rgb)
            .unwrap();
    }
    out
}

/// A PNG whose ICC profile has a PQ transfer in its cicp tag is HDR, with no cICP chunk.
#[test]
fn a_png_with_an_hdr_profile_stays_lossless_and_is_not_converted() {
    let input = png_with_profile(&moxcms::ColorProfile::new_display_p3_pq().encode().unwrap());

    let result = optimize(
        input.clone(),
        options(Quality::Smallest, MetadataPolicy::default()),
    )
    .unwrap();
    assert_eq!(result.report.score, 100.0);
    assert_eq!(samples_and_cicp(&result.bytes), samples_and_cicp(&input));
    for format in [ImageFormat::Jpeg, ImageFormat::WebP, ImageFormat::Avif] {
        let result = convert(
            input.clone(),
            format,
            options(Quality::Balanced, MetadataPolicy::default()),
        );
        assert!(
            matches!(&result, Err(EngineError::CannotConvert { reason }) if reason.contains("HDR")),
            "{format:?}: {result:?}"
        );
    }
}

/// What a phone may append after the last image of a gain-map JPEG, such as a Motion Photo
/// video, with its own location.
const VIDEO_TRAILER: &[u8] = b"\0\0\0\x18ftypmp42\0\0\0\0udta\xa9xyz+38.7204-009.1400/";

/// An HDR JPEG with a video after its gain map: the video goes as it would from any other JPEG.
/// It is zeroed where it is, so the file keeps its size and every offset, unless every
/// kind of metadata is kept.
#[test]
fn what_follows_the_last_image_of_an_hdr_jpeg_goes_with_the_metadata() {
    let input = [
        common::gain_map_jpeg(&camera_jpeg(), &photo_jpeg()),
        VIDEO_TRAILER.to_vec(),
    ]
    .concat();

    for policy in [
        MetadataPolicy::default(),
        policy(true, true),
        policy(false, false),
    ] {
        let fast = optimize_fast(input.clone(), policy, false).unwrap();
        assert_eq!(fast.bytes.len(), input.len(), "{policy:?}");
        assert!(!contains(&fast.bytes, b"+38.7204"), "{policy:?}");
        assert!(!contains(&fast.bytes, b"ftypmp42"), "{policy:?}");
        assert_eq!(fast.report.unchanged_reason, Some(UnchangedReason::Hdr));
    }
    let kept = optimize_fast(input.clone(), policy(false, true), false).unwrap();
    assert_eq!(kept.bytes, input);
}

/// An image after the primary that cannot be read, here because a segment's length runs past
/// the end of the file, may still hold metadata: it is zeroed whole.
#[test]
fn an_unreadable_image_after_the_primary_does_not_keep_its_metadata() {
    let broken = common::jpeg_with_segments(
        &photo_jpeg(),
        &[
            common::camera_jpeg_segments()[0].clone(),
            vec![0xFF, 0xE3, 0xFF, 0xF0],
        ],
    );
    let input = common::gain_map_jpeg(&camera_jpeg(), &broken);

    for policy in [MetadataPolicy::default(), policy(true, true)] {
        let fast = optimize_fast(input.clone(), policy, false).unwrap();
        assert_eq!(fast.bytes.len(), input.len(), "{policy:?}");
        assert!(
            !contains(&fast.bytes[input.len() - broken.len()..], b"Exif\0\0"),
            "{policy:?}"
        );
        assert!(!contains(&fast.bytes, &1234u32.to_le_bytes()), "{policy:?}");
    }
}

/// One XMP packet with the gain map's settings and a GPS position in a layout whose value is
/// not blanked on its own (spaces around "="): the location goes, the gain map's settings stay,
/// so the image is still HDR.
#[test]
fn removing_an_unusual_xmp_location_keeps_the_gain_map_settings() {
    let xmp = br#"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/" hdrgm:Version="1.0"/><rdf:Description xmlns:exif="http://ns.adobe.com/exif/1.0/" exif:GPSLatitude = "38,43.2057N"/></rdf:RDF></x:xmpmeta>"#;
    let app1 = common::jpeg_segment(
        0xE1,
        &[b"http://ns.adobe.com/xap/1.0/\0".as_slice(), xmp].concat(),
    );
    let input = common::with_mpf(&photo_jpeg(), &[app1], &[&photo_jpeg()]);

    for policy in [MetadataPolicy::default(), policy(true, true)] {
        let fast = optimize_fast(input.clone(), policy, false).unwrap();
        assert_eq!(fast.bytes.len(), input.len(), "{policy:?}");
        assert!(!contains(&fast.bytes, b"38,43.2057N"), "{policy:?}");
        assert!(
            contains(
                &fast.bytes,
                br#"<rdf:Description xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/" hdrgm:Version="1.0"/>"#
            ),
            "{policy:?}"
        );
        assert!(contains(&fast.bytes, b"<x:xmpmeta"), "{policy:?}");
        assert!(
            contains(&fast.bytes, b"</rdf:RDF></x:xmpmeta>"),
            "{policy:?}"
        );
    }
}

/// A PNG chunk the engine does not know, such as an app's private one, is not read, so it may
/// hold a location in any form: it goes unless every kind of metadata is kept. Known chunks
/// that describe the image stay.
#[test]
fn an_unknown_png_chunk_goes_with_the_metadata() {
    let phys = common::png_chunk(b"pHYs", &[0, 0, 0x0B, 0x13, 0, 0, 0x0B, 0x13, 1]);
    let private = common::png_chunk(b"prVt", b"Acme 38,43.2N");
    let input = common::png_with_chunks(&photo_png(), &[phys.clone(), private]);

    for policy in [
        MetadataPolicy::default(),
        policy(true, true),
        policy(false, false),
    ] {
        let fast = optimize_fast(input.clone(), policy, false).unwrap();
        assert!(!contains(&fast.bytes, b"prVt"), "{policy:?}");
        assert!(contains(&fast.bytes, &phys), "{policy:?}");
    }
    let kept = optimize_fast(input, policy(false, true), false).unwrap();
    assert!(contains(&kept.bytes, b"38,43.2N"));
}

/// APP0 and APP14 are kept for decoders only as JFIF and Adobe write them. Other data there is
/// not read, so it may hold a location in any form, and a JFIF thumbnail is other metadata.
#[test]
fn app0_and_app14_keep_only_what_decoders_need() {
    // JFIF 1.02, no units, a density of 1 × 1, and a 2 × 1 thumbnail.
    let jfif = [
        b"JFIF\0\x01\x02\0\0\x01\0\x01\x02\x01".as_slice(),
        b"THUMB!",
    ]
    .concat();
    let segments = [
        common::jpeg_segment(0xE0, &jfif),
        common::jpeg_segment(0xE0, b"AVI1 38,43.2N"),
        common::jpeg_segment(0xEE, b"Acme 9,8.1W"),
    ];
    let sdr = common::jpeg_with_segments(&photo_jpeg(), &segments);
    let hdr = common::gain_map_jpeg(&sdr, &photo_jpeg());

    for input in [&sdr, &hdr] {
        for policy in [MetadataPolicy::default(), policy(true, true)] {
            let fast = optimize_fast(input.clone(), policy, false).unwrap();
            assert!(!contains(&fast.bytes, b"38,43.2N"), "{policy:?}");
            assert!(!contains(&fast.bytes, b"9,8.1W"), "{policy:?}");
            assert!(contains(&fast.bytes, b"JFIF\0\x01\x02"), "{policy:?}");
            assert_eq!(
                contains(&fast.bytes, b"THUMB!"),
                policy.keep_other,
                "{policy:?}"
            );
        }
    }
}

/// An EXIF block (a TIFF file, little-endian) with one IFD of these entries, (tag, type, value),
/// and a thumbnail's IFD pointing to `thumbnail`.
fn exif_with(entries: &[(u16, u16, &[u8])], thumbnail: &[u8]) -> Vec<u8> {
    let first_size = 2 + 12 * entries.len() + 4;
    let thumbnail_ifd_at = 8 + first_size;
    let mut data_at = thumbnail_ifd_at + 2 + 2 * 12 + 4;
    let mut out = b"II\x2a\0\x08\0\0\0".to_vec();
    let mut data = Vec::new();
    out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
    for &(tag, kind, value) in entries {
        let unit = if kind == 3 { 2 } else { 1 };
        out.extend_from_slice(&tag.to_le_bytes());
        out.extend_from_slice(&kind.to_le_bytes());
        out.extend_from_slice(&((value.len() / unit) as u32).to_le_bytes());
        if value.len() <= 4 {
            out.extend_from_slice(&[value, &[0; 4]].concat()[..4]);
        } else {
            out.extend_from_slice(&(data_at as u32).to_le_bytes());
            data.extend_from_slice(value);
            data_at += value.len();
        }
    }
    out.extend_from_slice(&(thumbnail_ifd_at as u32).to_le_bytes());
    out.extend_from_slice(&2u16.to_le_bytes());
    for (tag, value) in [(0x0201u16, data_at), (0x0202, thumbnail.len())] {
        out.extend_from_slice(&tag.to_le_bytes());
        out.extend_from_slice(&4u16.to_le_bytes());
        out.extend_from_slice(&1u32.to_le_bytes());
        out.extend_from_slice(&(value as u32).to_le_bytes());
    }
    out.extend_from_slice(&0u32.to_le_bytes());
    [out, data, thumbnail.to_vec()].concat()
}

/// EXIF can carry other blocks: XMP (tag 0x02BC), Photoshop resources (0x8649), and a thumbnail
/// that is a JPEG with its own EXIF. A location in any of them goes with the location, while
/// the rest of the EXIF stays with other metadata.
#[test]
fn a_location_in_a_block_inside_exif_goes() {
    let xmp = common::xmp(true);
    let photoshop = [
        b"8BIM\x04\x24\0\0".as_slice(),
        &(xmp.len() as u32).to_be_bytes(),
        &xmp,
    ]
    .concat();
    let thumbnail = common::jpeg_with_segments(&photo_jpeg(), &common::camera_jpeg_segments()[..1]);
    let blocks: [(&str, Vec<u8>); 3] = [
        (
            "XMP",
            exif_with(&[(0x010F, 2, b"Acme\0"), (0x02BC, 7, &xmp)], b""),
        ),
        (
            "Photoshop",
            exif_with(&[(0x010F, 2, b"Acme\0"), (0x8649, 7, &photoshop)], b""),
        ),
        (
            "thumbnail",
            exif_with(&[(0x010F, 2, b"Acme\0")], &thumbnail),
        ),
    ];
    for (what, exif) in blocks {
        let app1 = common::jpeg_segment(0xE1, &[b"Exif\0\0".as_slice(), &exif].concat());
        let jpeg = common::jpeg_with_segments(&photo_jpeg(), &[app1]);
        let hdr = common::gain_map_jpeg(&jpeg, &photo_jpeg());
        let png = common::png_with_chunks(&photo_png(), &[common::png_chunk(b"eXIf", &exif)]);
        for input in [jpeg, hdr, png] {
            let fast = optimize_fast(input, policy(true, true), false).unwrap();
            assert!(!contains(&fast.bytes, b"38,43.2057N"), "{what}");
            assert!(!contains(&fast.bytes, &1234u32.to_le_bytes()), "{what}");
            assert!(exif_tags(&fast.bytes).contains(&exif::Tag::Make), "{what}");
        }
    }
}

/// Bytes of an HDR JPEG's EXIF that no entry points to, such as a sub-IFD the engine does not
/// follow or data an editor left behind, are other metadata too.
#[test]
fn exif_data_no_entry_points_to_goes_from_an_hdr_jpeg() {
    let exif = [
        exif_with(
            &[(0x010F, 2, b"Acme\0"), (0x0112, 3, &6u16.to_le_bytes())],
            b"",
        ),
        b"Jane Doe".to_vec(),
    ]
    .concat();
    let app1 = common::jpeg_segment(0xE1, &[b"Exif\0\0".as_slice(), &exif].concat());
    let input = common::gain_map_jpeg(
        &common::jpeg_with_segments(&photo_jpeg(), &[app1]),
        &photo_jpeg(),
    );

    let fast = optimize_fast(input.clone(), MetadataPolicy::default(), false).unwrap();

    assert_eq!(fast.bytes.len(), input.len());
    assert!(!contains(&fast.bytes, b"Jane Doe"));
    assert!(!contains(&fast.bytes, b"Acme"));
    assert_eq!(exif_orientation(&fast.bytes), Some(6));
}

/// An iPhone HDR photo (iOS 14 to 17): the gain map is an image listed in the MPF index and
/// marked only by XMP in Apple's namespace. It is HDR, so it keeps its gain map.
#[test]
fn an_apple_gain_map_is_kept() {
    let apple = br#"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description xmlns:HDRGainMap="http://ns.apple.com/HDRGainMap/1.0/" HDRGainMap:HDRGainMapVersion="65536"/></rdf:RDF></x:xmpmeta>"#;
    let app1 = [b"http://ns.adobe.com/xap/1.0/\0".as_slice(), apple].concat();
    let gain_map = common::jpeg_with_segments(&photo_jpeg(), &[common::jpeg_segment(0xE1, &app1)]);
    let input = common::with_mpf(&camera_jpeg(), &[], &[&gain_map]);

    let fast = optimize_fast(input.clone(), MetadataPolicy::default(), false).unwrap();

    assert_eq!(fast.report.unchanged_reason, Some(UnchangedReason::Hdr));
    assert_eq!(fast.bytes.len(), input.len());
    assert!(fast.bytes.ends_with(&gain_map));
    assert!(!has_gps_exif(&fast.bytes));
}

/// Bytes in a Motion Photo video can look like a JPEG. Only the images the MPF index lists are
/// kept; everything else after the primary is zeroed, so the video's location goes.
#[test]
fn only_the_images_the_index_lists_are_kept_after_an_hdr_primary() {
    // A start of image, an empty scan header, and then what reads as scan data.
    let lookalike = b"\xFF\xD8\xFF\xDA\x00\x02\xA9xyz+38.7204-009.1400/\xFF\xD9";
    let input = [
        common::gain_map_jpeg(&camera_jpeg(), &photo_jpeg()),
        VIDEO_TRAILER.to_vec(),
        lookalike.to_vec(),
    ]
    .concat();

    let fast = optimize_fast(input.clone(), MetadataPolicy::default(), false).unwrap();

    assert_eq!(fast.bytes.len(), input.len());
    assert!(!contains(&fast.bytes, b"+38.7204"));
    assert_eq!(fast.report.unchanged_reason, Some(UnchangedReason::Hdr));
}

/// When removing the metadata also removes what makes the image HDR, the report says so: a
/// listed gain map that cannot be read is zeroed with its metadata, and an XMP location inside
/// the gain map's settings, in a layout that is not blanked on its own, takes the settings.
#[test]
fn an_hdr_jpeg_that_loses_its_gain_map_is_reported_as_flattened() {
    let broken = common::jpeg_with_segments(&photo_jpeg(), &[vec![0xFF, 0xE3, 0xFF, 0xF0]]);
    let unreadable = common::gain_map_jpeg(&camera_jpeg(), &broken);
    let xmp = br#"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/" hdrgm:Version="1.0" exif:GPSLatitude = "38,43.2057N"/></rdf:RDF></x:xmpmeta>"#;
    let app1 = common::jpeg_segment(
        0xE1,
        &[b"http://ns.adobe.com/xap/1.0/\0".as_slice(), xmp].concat(),
    );
    let settings = common::with_mpf(&photo_jpeg(), &[app1], &[&photo_jpeg()]);

    for input in [unreadable, settings] {
        let fast = optimize_fast(input.clone(), MetadataPolicy::default(), false).unwrap();
        assert_eq!(fast.bytes.len(), input.len());
        assert!(fast.report.changed);
        assert_eq!(
            fast.report.unchanged_reason,
            Some(UnchangedReason::HdrFlattened)
        );
        assert!(!contains(&fast.bytes, b"38,43.2057N"));
    }
    // A gain map that is kept is reported as kept.
    let kept = optimize_fast(
        common::gain_map_jpeg(&camera_jpeg(), &photo_jpeg()),
        MetadataPolicy::default(),
        false,
    )
    .unwrap();
    assert_eq!(kept.report.unchanged_reason, Some(UnchangedReason::Hdr));
}
