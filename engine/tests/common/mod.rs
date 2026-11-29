//! Fixtures and independent checks shared by the engine tests.
#![allow(dead_code)]

use std::path::Path;

/// Reads a file from engine/tests/fixtures (sources in fixtures/README.md).
pub fn fixture(name: &str) -> Vec<u8> {
    let path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures")
        .join(name);
    std::fs::read(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()))
}

/// The realistic screenshot fixtures in fixtures/screenshots, each at 1x and 2x (#29): the
/// name, then the window size in points.
pub const SCREENSHOTS: [(&str, u32, u32); 5] = [
    ("settings", 820, 632),
    ("code", 900, 712),
    ("chart", 960, 692),
    ("article", 880, 732),
    ("dark", 900, 592),
];

/// RGB8 pixels, decoded with the pure-Rust decoders, not the engine.
pub struct Rgb {
    pub width: usize,
    pub height: usize,
    pub pixels: Vec<u8>,
}

pub fn is_webp(bytes: &[u8]) -> bool {
    bytes.starts_with(b"RIFF") && bytes.get(8..12) == Some(b"WEBP".as_slice())
}

pub fn is_avif(bytes: &[u8]) -> bool {
    bytes.get(4..12) == Some(b"ftypavif".as_slice())
}

/// Converts a WebP or AVIF to PNG with macOS ImageIO (`sips`): a decoder independent of the
/// engine's, and the one the apps people paste into use. Panics when it does not decode.
pub fn to_png_with_imageio(bytes: &[u8]) -> Vec<u8> {
    use std::sync::atomic::{AtomicUsize, Ordering};
    static NEXT: AtomicUsize = AtomicUsize::new(0);
    let dir = std::env::temp_dir().join(format!(
        "scrunch-engine-test-{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    ));
    std::fs::create_dir_all(&dir).unwrap();
    let (input, output) = (dir.join("input"), dir.join("output.png"));
    std::fs::write(&input, bytes).unwrap();
    let status = std::process::Command::new("sips")
        .args(["-s", "format", "png"])
        .arg(&input)
        .arg("--out")
        .arg(&output)
        .stdout(std::process::Stdio::null())
        .status()
        .unwrap();
    assert!(status.success(), "sips could not decode the image");
    let png = std::fs::read(&output).unwrap();
    std::fs::remove_dir_all(&dir).unwrap();
    png
}

/// Decodes a PNG, JPEG, WebP or AVIF. Panics when the bytes do not decode: every output must.
pub fn decode_rgb(bytes: &[u8]) -> Rgb {
    if is_webp(bytes) || is_avif(bytes) {
        return decode_rgb(&to_png_with_imageio(bytes));
    }
    if bytes.starts_with(b"\x89PNG") {
        let mut decoder = png::Decoder::new(std::io::Cursor::new(bytes));
        decoder.set_transformations(png::Transformations::normalize_to_color8());
        let mut reader = decoder.read_info().expect("PNG header decodes");
        let mut buf = vec![0; reader.output_buffer_size().unwrap()];
        let info = reader.next_frame(&mut buf).expect("PNG pixels decode");
        buf.truncate(info.buffer_size());
        let channels = info.color_type.samples();
        let pixels = buf
            .chunks(channels)
            .flat_map(|p| match channels {
                1 | 2 => [p[0], p[0], p[0]],
                _ => [p[0], p[1], p[2]],
            })
            .collect();
        Rgb {
            width: info.width as usize,
            height: info.height as usize,
            pixels,
        }
    } else {
        let options = zune_jpeg::zune_core::options::DecoderOptions::default()
            .jpeg_set_out_colorspace(zune_jpeg::zune_core::colorspace::ColorSpace::RGB);
        let mut decoder = zune_jpeg::JpegDecoder::new_with_options(
            zune_jpeg::zune_core::bytestream::ZCursor::new(bytes),
            options,
        );
        let pixels = decoder.decode().expect("JPEG decodes");
        let (width, height) = decoder.dimensions().unwrap();
        Rgb {
            width,
            height,
            pixels,
        }
    }
}

/// SSIMULACRA2 from the rust-av implementation, a different one from the engine's.
pub fn ssimulacra2(a: &Rgb, b: &Rgb) -> f64 {
    use ssimulacra2::{ColorPrimaries, Rgb as Frame, TransferCharacteristic};
    let frame = |img: &Rgb| {
        let data = img
            .pixels
            .chunks(3)
            .map(|p| [p[0], p[1], p[2]].map(|c| f32::from(c) / 255.0))
            .collect();
        Frame::new(
            data,
            img.width,
            img.height,
            TransferCharacteristic::SRGB,
            ColorPrimaries::BT709,
        )
        .unwrap()
    };
    ssimulacra2::compute_frame_ssimulacra2(frame(a), frame(b)).unwrap()
}
