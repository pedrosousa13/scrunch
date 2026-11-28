use scrunch_engine::{EngineError, MAX_DIMENSION, MAX_PIXELS, decode};

fn encode_png(
    width: u32,
    height: u32,
    color: png::ColorType,
    depth: png::BitDepth,
    data: &[u8],
) -> Vec<u8> {
    let mut out = Vec::new();
    let mut encoder = png::Encoder::new(&mut out, width, height);
    encoder.set_color(color);
    encoder.set_depth(depth);
    encoder
        .write_header()
        .unwrap()
        .write_image_data(data)
        .unwrap();
    out
}

/// A PNG that is only a valid signature and IHDR chunk claiming these dimensions.
fn png_header(width: u32, height: u32) -> Vec<u8> {
    let mut ihdr = b"IHDR".to_vec();
    ihdr.extend_from_slice(&width.to_be_bytes());
    ihdr.extend_from_slice(&height.to_be_bytes());
    ihdr.extend_from_slice(&[8, 6, 0, 0, 0]);
    let crc = crc32(&ihdr);
    let mut out = vec![0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13];
    out.extend_from_slice(&ihdr);
    out.extend_from_slice(&crc.to_be_bytes());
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

#[test]
fn rgba_png_decodes_to_its_pixels() {
    let pixels = [255, 0, 0, 255, 0, 255, 0, 128, 0, 0, 255, 0, 10, 20, 30, 40];
    let input = encode_png(2, 2, png::ColorType::Rgba, png::BitDepth::Eight, &pixels);

    let image = decode(input).unwrap();

    assert_eq!((image.width, image.height), (2, 2));
    assert_eq!(image.rgba, pixels);
}

#[test]
fn grayscale_16_bit_and_rgb_pngs_decode_to_rgba8() {
    let gray16 = encode_png(
        2,
        1,
        png::ColorType::Grayscale,
        png::BitDepth::Sixteen,
        &[0x12, 0x34, 0xAB, 0xCD],
    );
    assert_eq!(
        decode(gray16).unwrap().rgba,
        [0x12, 0x12, 0x12, 255, 0xAB, 0xAB, 0xAB, 255]
    );

    let rgb = encode_png(1, 1, png::ColorType::Rgb, png::BitDepth::Eight, &[1, 2, 3]);
    assert_eq!(decode(rgb).unwrap().rgba, [1, 2, 3, 255]);
}

#[test]
fn huge_dimensions_are_rejected_before_any_pixel_buffer_is_allocated() {
    let cases = [
        (100_000, 100_000),
        (MAX_DIMENSION + 1, 1),
        (1, MAX_DIMENSION + 1),
    ];
    for (width, height) in cases {
        match decode(png_header(width, height)) {
            Err(EngineError::ImageTooLarge {
                width: w,
                height: h,
            }) => assert_eq!((w, h), (width, height)),
            other => panic!("{width}x{height}: expected ImageTooLarge, got {other:?}"),
        }
    }
    // Under the dimension cap on both sides, but over the pixel cap.
    let side = (MAX_PIXELS as f64).sqrt() as u32 + 1;
    assert!(side <= MAX_DIMENSION);
    assert!(matches!(
        decode(png_header(side, side)),
        Err(EngineError::ImageTooLarge { .. })
    ));
}

#[test]
fn malformed_truncated_and_unknown_input_return_an_error() {
    let valid = encode_png(4, 4, png::ColorType::Rgba, png::BitDepth::Eight, &[7; 64]);
    let mut bad_crc = valid.clone();
    let last = bad_crc.len() - 20;
    bad_crc[last] ^= 0xFF;
    let cases: Vec<(&str, Vec<u8>)> = vec![
        ("empty", vec![]),
        ("text", b"hello, not an image".to_vec()),
        ("jpeg signature", vec![0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]),
        ("png signature only", valid[..8].to_vec()),
        ("header only", png_header(4, 4)),
        ("truncated", valid[..valid.len() / 2].to_vec()),
        ("corrupt idat", bad_crc),
    ];
    for (name, input) in cases {
        let result = std::panic::catch_unwind(|| decode(input));
        let result = result.unwrap_or_else(|_| panic!("{name}: engine panicked"));
        assert!(result.is_err(), "{name}: expected an error");
    }
}

#[test]
fn gray_alpha_png_expands_to_rgba() {
    let input = encode_png(
        3,
        1,
        png::ColorType::GrayscaleAlpha,
        png::BitDepth::Eight,
        &[10, 20, 30, 40, 50, 60],
    );

    let image = decode(input).unwrap();

    assert_eq!(image.rgba, [10, 10, 10, 20, 30, 30, 30, 40, 50, 50, 50, 60]);
}

fn corpus(name: &str) -> Vec<u8> {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/fuzz/corpus/untrusted_input/");
    std::fs::read(format!("{path}{name}")).unwrap()
}

#[test]
fn jpeg_decodes_to_opaque_rgba8() {
    for (name, width, height) in [
        ("rgb-4x4.jpg", 4, 4),
        ("photo-24x18-exif.jpg", 24, 18),
        ("gray-1x1.jpg", 1, 1),
    ] {
        let image = decode(corpus(name)).unwrap();

        assert_eq!((image.width, image.height), (width, height), "{name}");
        assert_eq!(image.rgba.len(), (width * height * 4) as usize, "{name}");
        assert!(image.rgba.chunks(4).all(|p| p[3] == 255), "{name}");
    }
    let gray = decode(corpus("gray-1x1.jpg")).unwrap();
    assert_eq!(gray.rgba[0], gray.rgba[1]);
    assert_eq!(gray.rgba[1], gray.rgba[2]);
}

#[test]
fn jpeg_with_huge_dimensions_is_rejected_before_decoding() {
    match decode(corpus("huge-header-60000x60000.jpg")) {
        Err(EngineError::ImageTooLarge { width, height }) => {
            assert_eq!((width, height), (60_000, 60_000))
        }
        other => panic!("expected ImageTooLarge, got {other:?}"),
    }
}

#[test]
fn truncated_jpeg_returns_an_error() {
    let result = decode(corpus("truncated.jpg"));

    assert!(
        matches!(result, Err(EngineError::InvalidJpeg { .. })),
        "got {result:?}"
    );
}
