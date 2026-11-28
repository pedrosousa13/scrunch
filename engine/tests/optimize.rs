use scrunch_engine::{OptimizeOptions, optimize};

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

    let result = optimize(input.clone(), OptimizeOptions::default()).unwrap();

    assert!(result.bytes.len() < input.len());
    assert!(result.report.changed);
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
