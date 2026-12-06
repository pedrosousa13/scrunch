mod common;

use scrunch_engine::{
    EngineError, ImageFormat, MetadataPolicy, OptimizeOptions, Quality, UnchangedReason, optimize,
    optimize_fast,
};

fn lossless() -> OptimizeOptions {
    OptimizeOptions {
        quality: Quality::Lossless,
        time_budget_ms: None,
        metadata: Default::default(),
        shrink_hdr: true,
        pure_rust_png: false,
        own_png_quantizer: false,
        pure_rust_webp: false,
        pure_rust_jpeg: false,
    }
}

/// Encodes an RGBA image with no deflate compression, so it has a lot of room to shrink.
fn uncompressed_png(width: u32, height: u32) -> (Vec<u8>, Vec<u8>) {
    let mut rgba = Vec::with_capacity((width * height * 4) as usize);
    for y in 0..height {
        for x in 0..width {
            rgba.extend_from_slice(&[(x % 256) as u8, (y % 256) as u8, 128, 255]);
        }
    }
    let mut out = Vec::new();
    {
        let mut encoder = png::Encoder::new(&mut out, width, height);
        encoder.set_color(png::ColorType::Rgba);
        encoder.set_depth(png::BitDepth::Eight);
        encoder.set_compression(png::Compression::NoCompression);
        let mut writer = encoder.write_header().unwrap();
        writer.write_image_data(&rgba).unwrap();
    }
    (out, rgba)
}

fn decode_rgba(bytes: &[u8]) -> Vec<u8> {
    let mut decoder = png::Decoder::new(std::io::Cursor::new(bytes));
    decoder.set_transformations(png::Transformations::EXPAND | png::Transformations::ALPHA);
    let mut reader = decoder.read_info().unwrap();
    let mut buf = vec![0; reader.output_buffer_size().unwrap()];
    let info = reader.next_frame(&mut buf).unwrap();
    assert_eq!(info.bit_depth, png::BitDepth::Eight);
    buf.truncate(info.buffer_size());
    buf
}

#[test]
fn compressible_png_comes_back_smaller_and_pixel_identical() {
    let (input, rgba) = uncompressed_png(64, 64);

    let result = optimize(input.clone(), lossless()).unwrap();

    assert!(result.bytes.len() < input.len());
    assert!(result.report.changed);
    assert_eq!(result.report.format, ImageFormat::Png);
    assert_eq!(result.report.score, 100.0);
    assert_eq!(result.report.unchanged_reason, None);
    assert_eq!(result.report.input_size, input.len() as u64);
    assert_eq!(result.report.output_size, result.bytes.len() as u64);
    assert_eq!(decode_rgba(&result.bytes), rgba);
}

/// A 1x1 grayscale PNG, 67 bytes: there is nothing left to remove.
const ALREADY_MINIMAL_PNG: &[u8] = &[
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x00, 0x00, 0x00, 0x00, 0x3A, 0x7E, 0x9B,
    0x55, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x60, 0x00, 0x00, 0x00,
    0x02, 0x00, 0x01, 0x48, 0xAF, 0xA4, 0x71, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
    0x42, 0x60, 0x82,
];

#[test]
fn png_that_does_not_get_smaller_is_returned_byte_identical() {
    let result = optimize(ALREADY_MINIMAL_PNG.to_vec(), OptimizeOptions::default()).unwrap();

    assert_eq!(result.bytes, ALREADY_MINIMAL_PNG);
    assert!(!result.report.changed);
    assert_eq!(result.report.input_size, 67);
    assert_eq!(result.report.output_size, 67);
    assert_eq!(
        result.report.unchanged_reason,
        Some(UnchangedReason::AlreadyOptimal)
    );
}

#[test]
fn non_png_and_corrupt_input_return_an_error() {
    let truncated = ALREADY_MINIMAL_PNG[..40].to_vec();
    let mut bad_crc = ALREADY_MINIMAL_PNG.to_vec();
    bad_crc[45] ^= 0xFF;
    let cases: Vec<(&str, Vec<u8>)> = vec![
        ("empty", vec![]),
        ("text", b"hello, not an image".to_vec()),
        ("jpeg signature", vec![0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]),
        ("png signature only", ALREADY_MINIMAL_PNG[..8].to_vec()),
        ("truncated", truncated),
        ("corrupt idat", bad_crc),
    ];
    for (name, input) in cases {
        let result = std::panic::catch_unwind(|| optimize(input, OptimizeOptions::default()));
        let result = result.unwrap_or_else(|_| panic!("{name}: engine panicked"));
        assert!(result.is_err(), "{name}: expected an error");
    }
}

#[test]
fn huge_dimensions_are_rejected_before_optimizing() {
    // IHDR claiming 100000x100000 RGBA, then an empty IDAT and IEND.
    let mut input = vec![0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A];
    input.extend_from_slice(&[0, 0, 0, 13, b'I', b'H', b'D', b'R']);
    input.extend_from_slice(&[
        0x00, 0x01, 0x86, 0xA0, 0x00, 0x01, 0x86, 0xA0, 8, 6, 0, 0, 0,
    ]);
    input.extend_from_slice(&[0xA8, 0x52, 0x0B, 0xC8]);
    input.extend_from_slice(&[0, 0, 0, 0, b'I', b'D', b'A', b'T', 0x35, 0xAF, 0x06, 0x1E]);
    input.extend_from_slice(&ALREADY_MINIMAL_PNG[ALREADY_MINIMAL_PNG.len() - 12..]);

    let result = optimize(input, OptimizeOptions::default());

    assert!(
        matches!(
            result,
            Err(EngineError::ImageTooLarge {
                width: 100_000,
                height: 100_000
            })
        ),
        "got {result:?}"
    );
}

/// A 4x4 RGB PNG with a 13-byte suggested palette: oxipng takes it, but the PNG spec and the
/// pure-Rust decoder do not.
fn rgb_png_with_13_byte_palette() -> Vec<u8> {
    fn chunk(out: &mut Vec<u8>, kind: &[u8; 4], data: &[u8]) {
        out.extend_from_slice(&(data.len() as u32).to_be_bytes());
        let start = out.len();
        out.extend_from_slice(kind);
        out.extend_from_slice(data);
        let crc = crc32(&out[start..]);
        out.extend_from_slice(&crc.to_be_bytes());
    }
    let mut out = vec![0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A];
    chunk(&mut out, b"IHDR", &[0, 0, 0, 4, 0, 0, 0, 4, 8, 2, 0, 0, 0]);
    chunk(&mut out, b"PLTE", &[0; 13]);
    // zlib stored block holding 4 rows of filter byte 0 + 12 zero bytes.
    let raw = [0u8; 4 * 13];
    let mut idat = vec![
        0x78,
        0x01,
        0x01,
        raw.len() as u8,
        0,
        !(raw.len() as u8),
        0xFF,
    ];
    idat.extend_from_slice(&raw);
    idat.extend_from_slice(&adler32(&raw).to_be_bytes());
    chunk(&mut out, b"IDAT", &idat);
    chunk(&mut out, b"IEND", &[]);
    out
}

fn crc32(bytes: &[u8]) -> u32 {
    let mut crc = 0xFFFF_FFFFu32;
    for &b in bytes {
        crc ^= b as u32;
        for _ in 0..8 {
            crc = if crc & 1 == 1 {
                (crc >> 1) ^ 0xEDB8_8320
            } else {
                crc >> 1
            };
        }
    }
    !crc
}

fn adler32(bytes: &[u8]) -> u32 {
    let (mut a, mut b) = (1u32, 0u32);
    for &x in bytes {
        a = (a + x as u32) % 65521;
        b = (b + a) % 65521;
    }
    (b << 16) | a
}

#[test]
fn input_the_pure_rust_decoder_rejects_never_reaches_oxipng() {
    let input = rgb_png_with_13_byte_palette();
    assert!(scrunch_engine::decode(input.clone()).is_err());

    let result = optimize(input, OptimizeOptions::default());

    assert!(
        matches!(result, Err(EngineError::InvalidPng { .. })),
        "got {result:?}"
    );
}

#[test]
fn fast_tier_png_comes_back_smaller_and_pixel_identical() {
    let (input, rgba) = uncompressed_png(64, 64);

    let result = optimize_fast(input.clone(), Default::default(), false).unwrap();

    assert!(result.bytes.len() < input.len());
    assert!(result.report.changed);
    assert_eq!(result.report.format, ImageFormat::Png);
    assert_eq!(result.report.score, 100.0);
    assert_eq!(result.report.output_size, result.bytes.len() as u64);
    assert_eq!(decode_rgba(&result.bytes), rgba);
}

#[test]
fn fast_tier_keeps_every_pixel_of_the_screenshot() {
    let input = common::fixture("screenshot.png");

    let result = optimize_fast(input.clone(), Default::default(), false).unwrap();

    assert!(result.bytes.len() < input.len());
    assert_eq!(decode_rgba(&result.bytes), decode_rgba(&input));
}

#[test]
fn fast_tier_returns_a_png_that_does_not_get_smaller_byte_identical() {
    let result = optimize_fast(ALREADY_MINIMAL_PNG.to_vec(), Default::default(), false).unwrap();

    assert_eq!(result.bytes, ALREADY_MINIMAL_PNG);
    assert!(!result.report.changed);
    assert_eq!(
        result.report.unchanged_reason,
        Some(UnchangedReason::AlreadyOptimal)
    );
}

/// The fast tier has no lossless JPEG step: with all metadata kept, there is nothing to do.
#[test]
fn fast_tier_leaves_a_jpeg_with_nothing_to_remove_as_it_is() {
    let input = common::fixture("photo-12mp.jpg");
    let keep_all = MetadataPolicy {
        remove_location: false,
        keep_other: true,
    };

    let result = optimize_fast(input.clone(), keep_all, false).unwrap();

    assert_eq!(result.bytes, input);
    assert!(!result.report.changed);
    assert_eq!(result.report.format, ImageFormat::Jpeg);
}

#[test]
fn fast_tier_rejects_what_the_pure_rust_decoder_rejects() {
    let result = optimize_fast(rgb_png_with_13_byte_palette(), Default::default(), false);

    assert!(
        matches!(result, Err(EngineError::InvalidPng { .. })),
        "got {result:?}"
    );
    assert!(matches!(
        optimize_fast(b"hello, not an image".to_vec(), Default::default(), false),
        Err(EngineError::UnsupportedFormat)
    ));
}

/// 4 × 4 RGBA, every pixel opaque but, when `transparent`, one half transparent pixel.
fn rgba_png(transparent: bool) -> Vec<u8> {
    let mut rgba: Vec<u8> = (0..16u8)
        .flat_map(|i| [i * 16, 255 - i * 16, 128, 255])
        .collect();
    if transparent {
        rgba[4 * 5 + 3] = 128;
    }
    common::encode_rgba(4, 4, &rgba)
}

#[test]
fn both_tiers_report_whether_the_image_has_transparent_pixels() {
    let policy = MetadataPolicy::default();
    for (input, transparent) in [
        (rgba_png(true), true),
        (rgba_png(false), false),
        (common::fixture("photo-12mp.jpg"), false),
    ] {
        let fast = optimize_fast(input.clone(), policy, false).unwrap();
        let full = optimize(input, lossless()).unwrap();

        assert_eq!(fast.transparent, transparent);
        assert_eq!(full.transparent, transparent);
    }
}
