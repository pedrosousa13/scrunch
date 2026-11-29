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

/// RGBA8 pixels with straight alpha, decoded with the pure-Rust PNG decoder, not the engine.
pub struct Rgba {
    pub width: usize,
    pub height: usize,
    pub pixels: Vec<u8>,
}

/// Decodes a PNG to 8-bit RGBA. Panics when the bytes do not decode.
pub fn decode_rgba(bytes: &[u8]) -> Rgba {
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
            1 => [p[0], p[0], p[0], 255],
            2 => [p[0], p[0], p[0], p[1]],
            3 => [p[0], p[1], p[2], 255],
            _ => [p[0], p[1], p[2], p[3]],
        })
        .collect();
    Rgba {
        width: info.width as usize,
        height: info.height as usize,
        pixels,
    }
}

/// SSIMULACRA2 for images with alpha, the way the reference tool (libjxl's ssimulacra2)
/// scores them: both images composited over a dark (0.1) and a light (0.9) gray background,
/// in the encoded sRGB values, and the lower of the two scores. Uses the rust-av
/// implementation, a different one from the engine's.
pub fn ssimulacra2_alpha(a: &Rgba, b: &Rgba) -> f64 {
    let over = |img: &Rgba, background: f32| Rgb {
        width: img.width,
        height: img.height,
        pixels: img
            .pixels
            .chunks(4)
            .flat_map(|p| {
                let alpha = f32::from(p[3]) / 255.0;
                [p[0], p[1], p[2]].map(|c| {
                    let blended = f32::from(c) / 255.0 * alpha + background * (1.0 - alpha);
                    (blended * 255.0).round() as u8
                })
            })
            .collect(),
    };
    [0.1, 0.9]
        .map(|background| ssimulacra2(&over(a, background), &over(b, background)))
        .into_iter()
        .fold(f64::INFINITY, f64::min)
}

/// A window screenshot with a transparent drop shadow, the way macOS saves one: the opaque
/// screenshot fixture `name` with rounded, anti-aliased corners on a transparent canvas, over a
/// soft black shadow. Every alpha from 0 to 255 occurs. Encoded as an RGBA PNG.
pub fn window_with_shadow(name: &str) -> Vec<u8> {
    let window = decode_rgb(&fixture(name));
    let scale = (window.width / 800).max(1);
    shadowed(window, scale)
}

/// [`window_with_shadow`] at exactly `width` × `height`: the window stretched (nearest
/// neighbor) to fill the canvas inside the shadow margin. For large-image tests, such as a
/// screenshot of a 6K display.
pub fn window_with_shadow_sized(name: &str, width: usize, height: usize) -> Vec<u8> {
    let source = decode_rgb(&fixture(name));
    let scale = (width / 1000).max(1);
    let (ww, wh) = (width - 80 * scale, height - 80 * scale);
    let mut pixels = Vec::with_capacity(ww * wh * 3);
    for y in 0..wh {
        let sy = y * source.height / wh;
        for x in 0..ww {
            let i = (sy * source.width + x * source.width / ww) * 3;
            pixels.extend_from_slice(&source.pixels[i..i + 3]);
        }
    }
    let window = Rgb {
        width: ww,
        height: wh,
        pixels,
    };
    shadowed(window, scale)
}

/// The window on a transparent canvas with a margin of 40 × `scale` pixels on every side.
fn shadowed(window: Rgb, scale: usize) -> Vec<u8> {
    let scale = scale as f32;
    let (margin, radius, sigma) = (40.0 * scale, 10.0 * scale, 14.0 * scale);
    let (ww, wh) = (window.width as f32, window.height as f32);
    let (width, height) = (
        window.width + 2 * margin as usize,
        window.height + 2 * margin as usize,
    );
    // Signed distance from (x, y) to the window's rounded rectangle, shifted down by `dy`.
    let distance = |x: f32, y: f32, dy: f32| {
        let qx = (x - margin - ww / 2.0).abs() - (ww / 2.0 - radius);
        let qy = (y - margin - dy - wh / 2.0).abs() - (wh / 2.0 - radius);
        qx.max(0.0).hypot(qy.max(0.0)) + qx.max(qy).min(0.0) - radius
    };
    let mut rgba = Vec::with_capacity(width * height * 4);
    for y in 0..height {
        for x in 0..width {
            let (px, py) = (x as f32 + 0.5, y as f32 + 0.5);
            let coverage = (0.5 - distance(px, py, 0.0)).clamp(0.0, 1.0);
            let shadow = 0.5 * (-(distance(px, py, sigma / 2.0).max(0.0) / sigma).powi(2)).exp();
            let alpha = coverage + shadow * (1.0 - coverage);
            let color = if coverage > 0.0 {
                let (wx, wy) = (x - margin as usize, y - margin as usize);
                let i = (wy * window.width + wx) * 3;
                // Over a black shadow, the straight color is the window color scaled down.
                window.pixels[i..i + 3]
                    .iter()
                    .map(|&c| (f32::from(c) * coverage / alpha).round() as u8)
                    .collect()
            } else {
                vec![0, 0, 0]
            };
            rgba.extend(color);
            rgba.push((alpha * 255.0).round() as u8);
        }
    }
    encode_rgba(width as u32, height as u32, &rgba)
}

/// Encodes 8-bit RGBA pixels as a PNG.
pub fn encode_rgba(width: u32, height: u32, rgba: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    {
        let mut encoder = png::Encoder::new(&mut out, width, height);
        encoder.set_color(png::ColorType::Rgba);
        encoder
            .write_header()
            .unwrap()
            .write_image_data(rgba)
            .unwrap();
    }
    out
}
