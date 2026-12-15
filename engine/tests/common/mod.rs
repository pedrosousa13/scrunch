//! Fixtures and independent checks shared by the engine tests.
#![allow(dead_code)]

use std::path::Path;
use std::time::Duration;

/// How far past the budget a timed call may end, in the timing tests: the longest step the
/// search does not interrupt, one jpegli encode of the 12 MP fixture (about 300 ms) or one
/// oxipng compression the estimate got wrong, plus scheduling noise.
pub const OVERRUN: Duration = Duration::from_millis(500);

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

/// An EXIF block (a TIFF file, little-endian) like a phone camera writes: in the first IFD the
/// camera make and, when given, the orientation; an EXIF IFD with the capture date; and a GPS IFD
/// with a latitude and longitude. Values longer than four bytes sit after the IFDs, as cameras
/// write them.
pub fn camera_exif(orientation: Option<u16>) -> Vec<u8> {
    // (tag, type, count, value bytes); a pointer to a sub-IFD is a LONG patched in below.
    type Entry = (u16, u16, u32, Vec<u8>);
    let rational = |n: u32, d: u32| [n.to_le_bytes(), d.to_le_bytes()].concat();
    let mut ifd0: Vec<Entry> = vec![(0x010F, 2, 5, b"Acme\0".to_vec())];
    if let Some(orientation) = orientation {
        ifd0.push((0x0112, 3, 1, orientation.to_le_bytes().to_vec()));
    }
    ifd0.push((0x8769, 4, 1, vec![0; 4]));
    ifd0.push((0x8825, 4, 1, vec![0; 4]));
    let exif_ifd: Vec<Entry> = vec![(0x9003, 2, 20, b"2026:11:29 10:00:00\0".to_vec())];
    let gps_ifd: Vec<Entry> = vec![
        (0x0001, 2, 2, b"N\0".to_vec()),
        (
            0x0002,
            5,
            3,
            [rational(38, 1), rational(43, 1), rational(1234, 100)].concat(),
        ),
        (0x0003, 2, 2, b"W\0".to_vec()),
        (
            0x0004,
            5,
            3,
            [rational(9, 1), rational(8, 1), rational(5678, 100)].concat(),
        ),
    ];
    let ifd_size = |ifd: &[Entry]| 2 + 12 * ifd.len() + 4;
    let ifd0_at = 8;
    let exif_at = ifd0_at + ifd_size(&ifd0);
    let gps_at = exif_at + ifd_size(&exif_ifd);
    let mut data_at = gps_at + ifd_size(&gps_ifd);
    for (tag, _, _, value) in &mut ifd0 {
        match tag {
            0x8769 => *value = (exif_at as u32).to_le_bytes().to_vec(),
            0x8825 => *value = (gps_at as u32).to_le_bytes().to_vec(),
            _ => {}
        }
    }
    let mut out = b"II\x2a\x00".to_vec();
    out.extend_from_slice(&(ifd0_at as u32).to_le_bytes());
    let mut data = Vec::new();
    for ifd in [&ifd0, &exif_ifd, &gps_ifd] {
        out.extend_from_slice(&(ifd.len() as u16).to_le_bytes());
        for (tag, kind, count, value) in ifd {
            out.extend_from_slice(&tag.to_le_bytes());
            out.extend_from_slice(&kind.to_le_bytes());
            out.extend_from_slice(&count.to_le_bytes());
            if value.len() <= 4 {
                let mut inline = value.clone();
                inline.resize(4, 0);
                out.extend_from_slice(&inline);
            } else {
                out.extend_from_slice(&(data_at as u32).to_le_bytes());
                data.extend_from_slice(value);
                data_at += value.len();
            }
        }
        out.extend_from_slice(&0u32.to_le_bytes());
    }
    out.extend_from_slice(&data);
    out
}

/// An XMP packet with a creator tool and, when `gps` is set, a GPS position in the EXIF
/// namespace, as Lightroom and phones write it.
pub fn xmp(gps: bool) -> Vec<u8> {
    let position = if gps {
        r#" exif:GPSLatitude="38,43.2057N" exif:GPSLongitude="9,8.9463W""#
    } else {
        ""
    };
    format!(
        r#"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmlns:exif="http://ns.adobe.com/exif/1.0/" xmp:CreatorTool="Acme Camera"{position}/></rdf:RDF></x:xmpmeta>"#
    )
    .into_bytes()
}

/// A JPEG segment: marker, 16-bit length, data.
pub fn jpeg_segment(marker: u8, data: &[u8]) -> Vec<u8> {
    let len = u16::try_from(data.len() + 2).unwrap();
    [&[0xFF, marker][..], &len.to_be_bytes(), data].concat()
}

/// Whether a JPEG's frame is progressive (SOF2) rather than sequential (SOF0 or SOF1): the
/// marker of the first start-of-frame segment.
pub fn jpeg_is_progressive(jpeg: &[u8]) -> bool {
    let mut at = 2;
    while at + 4 <= jpeg.len() && jpeg[at] == 0xFF {
        match jpeg[at + 1] {
            0xC0 | 0xC1 => return false,
            0xC2 => return true,
            _ => at += 2 + usize::from(u16::from_be_bytes([jpeg[at + 2], jpeg[at + 3]])),
        }
    }
    panic!("no start-of-frame segment before the scan data");
}

/// `jpeg` with `segments` inserted right after its start-of-image marker.
pub fn jpeg_with_segments(jpeg: &[u8], segments: &[Vec<u8>]) -> Vec<u8> {
    assert!(jpeg.starts_with(&[0xFF, 0xD8]));
    [&jpeg[..2], &segments.concat(), &jpeg[2..]].concat()
}

/// The metadata a phone photo carries, as JPEG segments: EXIF with an orientation of 6 and a
/// GPS position, XMP with a GPS position, IPTC and a comment.
pub fn camera_jpeg_segments() -> Vec<Vec<u8>> {
    vec![
        jpeg_segment(
            0xE1,
            &[b"Exif\0\0".as_slice(), &camera_exif(Some(6))].concat(),
        ),
        jpeg_segment(
            0xE1,
            &[b"http://ns.adobe.com/xap/1.0/\0".as_slice(), &xmp(true)].concat(),
        ),
        jpeg_segment(
            0xED,
            b"Photoshop 3.0\08BIM\x04\x04\0\0\0\0\0\x05\x1c\x02\x5a\0\x00",
        ),
        jpeg_segment(0xFE, b"Shot on an Acme Camera"),
    ]
}

/// A PNG chunk: length, name, data, CRC.
pub fn png_chunk(name: &[u8; 4], data: &[u8]) -> Vec<u8> {
    let mut crc = crc32fast::Hasher::new();
    crc.update(name);
    crc.update(data);
    [
        &u32::try_from(data.len()).unwrap().to_be_bytes()[..],
        name,
        data,
        &crc.finalize().to_be_bytes(),
    ]
    .concat()
}

/// `png` with `chunks` inserted right after its IHDR chunk.
pub fn png_with_chunks(png: &[u8], chunks: &[Vec<u8>]) -> Vec<u8> {
    // Signature (8), then IHDR: length (4), name (4), 13 bytes of data, CRC (4).
    let at = 8 + 4 + 4 + 13 + 4;
    assert_eq!(&png[12..16], b"IHDR");
    [&png[..at], &chunks.concat(), &png[at..]].concat()
}

/// The metadata a PNG from a phone or an editor carries: eXIf with an orientation of 6 and a GPS
/// position, XMP with a GPS position in iTXt, a comment in tEXt and a tIME.
pub fn camera_png_chunks() -> Vec<Vec<u8>> {
    vec![
        png_chunk(b"eXIf", &camera_exif(Some(6))),
        png_chunk(
            b"iTXt",
            &[b"XML:com.adobe.xmp\0\0\0\0\0".as_slice(), &xmp(true)].concat(),
        ),
        png_chunk(b"tEXt", b"Comment\0Shot on an Acme Camera"),
        png_chunk(b"tIME", &[0x07, 0xEA, 11, 29, 10, 0, 0]),
    ]
}

/// The EXIF tags in a JPEG, PNG or WebP, read with kamadak-exif, not the engine; empty when it
/// has no EXIF.
pub fn exif_tags(bytes: &[u8]) -> Vec<exif::Tag> {
    exif::Reader::new()
        .read_from_container(&mut std::io::Cursor::new(bytes))
        .map(|exif| exif.fields().map(|f| f.tag).collect())
        .unwrap_or_default()
}

/// The EXIF orientation in a JPEG or PNG, read with kamadak-exif; None when it has none.
pub fn exif_orientation(bytes: &[u8]) -> Option<u32> {
    let exif = exif::Reader::new()
        .read_from_container(&mut std::io::Cursor::new(bytes))
        .ok()?;
    exif.get_field(exif::Tag::Orientation, exif::In::PRIMARY)?
        .value
        .get_uint(0)
}

/// True when any GPS tag is in the EXIF of a JPEG, PNG or WebP.
pub fn has_gps_exif(bytes: &[u8]) -> bool {
    exif_tags(bytes)
        .iter()
        .any(|tag| tag.context() == exif::Context::Gps)
}

/// True when the bytes contain `needle` anywhere: for checking that no trace of a text is left.
pub fn contains(bytes: &[u8], needle: &[u8]) -> bool {
    bytes.windows(needle.len()).any(|w| w == needle)
}

/// A Multi-Picture Format index (APP2 data) listing one image for each (size, offset) entry,
/// big-endian. The offsets count from the index's TIFF header, just after "MPF\0"; the first
/// image, the primary, is at offset 0.
pub fn mpf_index(entries: &[(u32, u32)]) -> Vec<u8> {
    let typed: Vec<_> = entries
        .iter()
        .map(|&(size, offset)| (0, size, offset))
        .collect();
    typed_mpf_index(&typed)
}

/// [`mpf_index`] with each entry's type code, such as [`MPF_LARGE_THUMBNAIL`], before its size
/// and offset.
pub fn typed_mpf_index(entries: &[(u32, u32, u32)]) -> Vec<u8> {
    let images = entries.len() as u32;
    let mut tiff = b"MPF\0MM\0\x2a\0\0\0\x08".to_vec();
    tiff.extend_from_slice(&3u16.to_be_bytes());
    // MPFVersion "0100", NumberOfImages, MPEntry (16 bytes per image, after the IFD).
    tiff.extend_from_slice(&[0xB0, 0x00, 0, 7, 0, 0, 0, 4]);
    tiff.extend_from_slice(b"0100");
    tiff.extend_from_slice(&[0xB0, 0x01, 0, 4, 0, 0, 0, 1]);
    tiff.extend_from_slice(&images.to_be_bytes());
    tiff.extend_from_slice(&[0xB0, 0x02, 0, 7]);
    tiff.extend_from_slice(&(16 * images).to_be_bytes());
    tiff.extend_from_slice(&(8 + 2 + 3 * 12 + 4u32).to_be_bytes());
    tiff.extend_from_slice(&0u32.to_be_bytes());
    for &(kind, size, offset) in entries {
        // Attributes (the type code in the low 24 bits), size, offset, and two dependent image
        // entries.
        tiff.extend_from_slice(&kind.to_be_bytes());
        tiff.extend_from_slice(&size.to_be_bytes());
        tiff.extend_from_slice(&offset.to_be_bytes());
        tiff.extend_from_slice(&[0; 4]);
    }
    tiff
}

/// `primary` with `segments` and a Multi-Picture Format index after its start of image, then
/// `others` appended after its end of image, each listed in the index where it is, as cameras
/// and phones write it.
pub fn with_mpf(primary: &[u8], segments: &[Vec<u8>], others: &[&[u8]]) -> Vec<u8> {
    let typed: Vec<_> = others.iter().map(|&other| (0, other)).collect();
    with_typed_mpf(primary, segments, &typed)
}

/// The MPF type code of a large thumbnail (VGA), as cameras list a preview.
pub const MPF_LARGE_THUMBNAIL: u32 = 0x01_0001;

/// The MPF type code of a baseline MP primary image, as the index lists the primary.
pub const MPF_BASELINE_PRIMARY: u32 = 0x03_0000;

/// [`with_mpf`] with each other image's MPF type code; 0 is undefined, as Ultra HDR lists its
/// gain map.
pub fn with_typed_mpf(primary: &[u8], segments: &[Vec<u8>], others: &[(u32, &[u8])]) -> Vec<u8> {
    let build = |entries: &[(u32, u32, u32)]| {
        let index = jpeg_segment(0xE2, &typed_mpf_index(entries));
        jpeg_with_segments(primary, &[segments, &[index]].concat())
    };
    let placeholder = vec![(0, 0, 0); others.len() + 1];
    let first = build(&placeholder);
    let tiff_at = first.windows(4).position(|w| w == b"MPF\0").unwrap() + 4;
    let mut entries = vec![(MPF_BASELINE_PRIMARY, first.len() as u32, 0)];
    let mut at = first.len();
    for &(kind, other) in others {
        entries.push((kind, other.len() as u32, (at - tiff_at) as u32));
        at += other.len();
    }
    [
        build(&entries),
        others.iter().map(|&(_, o)| o).collect::<Vec<_>>().concat(),
    ]
    .concat()
}

/// An XMP packet in the hdrgm namespace, as APP1 data, that marks an Ultra HDR primary image.
pub fn hdrgm_xmp() -> Vec<u8> {
    let xmp = br#"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/" hdrgm:Version="1.0"/></rdf:RDF></x:xmpmeta>"#;
    [b"http://ns.adobe.com/xap/1.0/\0".as_slice(), xmp].concat()
}

/// A synthetic gain-map HDR JPEG in the Ultra HDR layout: `primary` with XMP in the hdrgm
/// namespace and a Multi-Picture Format index listing it and the gain map, which is appended
/// after the primary's end of image.
pub fn gain_map_jpeg(primary: &[u8], gain_map: &[u8]) -> Vec<u8> {
    with_mpf(primary, &[jpeg_segment(0xE1, &hdrgm_xmp())], &[gain_map])
}

/// A cICP chunk: BT.2020 primaries, PQ (16) or HLG (18) transfer, full range.
pub fn cicp_chunk(transfer: u8) -> Vec<u8> {
    png_chunk(b"cICP", &[9, transfer, 0, 1])
}

/// The start of an ISO 21496-1 gain map metadata segment (APP2 data): the namespace, then a
/// version.
pub const ISO_GAIN_MAP: &[u8] = b"urn:iso:std:iso:ts:21496:-1\0\0\0\0\0";

/// A camera JPEG with a preview: `primary` with a Multi-Picture Format index listing both,
/// then `preview` appended after the primary's end of image, as cameras write it. Not HDR.
pub fn preview_jpeg(primary: &[u8], preview: &[u8]) -> Vec<u8> {
    with_mpf(primary, &[], &[preview])
}

/// An EXIF block whose GPS IFD ends right after its last entry's value, a two-byte string,
/// short of the four bytes an entry's value field takes. Found in review: rebuilding it read
/// past the end.
pub fn exif_with_short_last_entry() -> Vec<u8> {
    let mut tiff = b"II\x2a\0\x08\0\0\0".to_vec();
    // The first IFD: one entry, the GPS IFD at offset 26.
    tiff.extend_from_slice(&[1, 0, 0x25, 0x88, 4, 0, 1, 0, 0, 0, 26, 0, 0, 0, 0, 0, 0, 0]);
    // The GPS IFD: one entry, GPSLatitudeRef, "N".
    tiff.extend_from_slice(&[1, 0, 1, 0, 2, 0, 2, 0, 0, 0, b'N', 0]);
    tiff
}

/// An EXIF block whose GPS IFD has `entries` entries that all point to the same `size` bytes.
pub fn exif_with_shared_gps_values(entries: u16, size: u32) -> Vec<u8> {
    let mut tiff = b"II\x2a\0\x08\0\0\0".to_vec();
    tiff.extend_from_slice(&[1, 0, 0x25, 0x88, 4, 0, 1, 0, 0, 0, 26, 0, 0, 0, 0, 0, 0, 0]);
    let values_at = 26 + 2 + 12 * u32::from(entries) + 4;
    tiff.extend_from_slice(&entries.to_le_bytes());
    for tag in 1..=entries {
        tiff.extend_from_slice(&tag.to_le_bytes());
        tiff.extend_from_slice(&7u16.to_le_bytes());
        tiff.extend_from_slice(&size.to_le_bytes());
        tiff.extend_from_slice(&values_at.to_le_bytes());
    }
    tiff.extend_from_slice(&[0; 4]);
    tiff.extend(std::iter::repeat_n(7, size as usize));
    tiff
}

/// Ultra HDR's primary XMP (APP1 data): hdrgm settings and the container directory, which gives
/// the gain map's length.
pub fn ultra_hdr_container_xmp(gain_map_length: usize) -> Vec<u8> {
    let xmp = format!(
        r#"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/" xmlns:Container="http://ns.google.com/photos/1.0/container/" xmlns:Item="http://ns.google.com/photos/1.0/container/item/" hdrgm:Version="1.0"><Container:Directory><rdf:Seq><rdf:li rdf:parseType="Resource"><Container:Item Item:Semantic="Primary" Item:Mime="image/jpeg"/></rdf:li><rdf:li rdf:parseType="Resource"><Container:Item Item:Semantic="GainMap" Item:Mime="image/jpeg" Item:Length="{gain_map_length}"/></rdf:li></rdf:Seq></Container:Directory></rdf:Description></rdf:RDF></x:xmpmeta>"#
    );
    [b"http://ns.adobe.com/xap/1.0/\0".as_slice(), xmp.as_bytes()].concat()
}

/// The gain map image's XMP (APP1 data) as Ultra HDR writes it: the gain map's settings.
pub fn ultra_hdr_gain_map_xmp() -> Vec<u8> {
    let xmp = br#"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/" hdrgm:Version="1.0" hdrgm:GainMapMax="2.0" hdrgm:HDRCapacityMax="2.0"/></rdf:RDF></x:xmpmeta>"#;
    [b"http://ns.adobe.com/xap/1.0/\0".as_slice(), xmp.as_slice()].concat()
}

/// An Ultra HDR file: `primary` with `segments`, the container XMP and an index, then
/// `gain_map` with its hdrgm XMP added.
pub fn ultra_hdr(primary: &[u8], segments: &[Vec<u8>], gain_map: &[u8]) -> Vec<u8> {
    let gain_map = jpeg_with_segments(gain_map, &[jpeg_segment(0xE1, &ultra_hdr_gain_map_xmp())]);
    let mut segments = segments.to_vec();
    segments.push(jpeg_segment(0xE1, &ultra_hdr_container_xmp(gain_map.len())));
    with_mpf(primary, &segments, &[&gain_map])
}

/// A gain map for `photo`, as phones make one (#171): a quarter of its width and height, one
/// channel, smooth, with a floor everywhere and higher where the photo's highlights are, which
/// an HDR display brightens. (width, height, one byte per pixel).
pub fn gain_map_pixels(photo: &Rgb) -> (usize, usize, Vec<u8>) {
    let (width, height) = (photo.width / 4, photo.height / 4);
    let mut gain = Vec::with_capacity(width * height);
    for y in 0..height {
        for x in 0..width {
            let mut sum = 0.0;
            for dy in 0..4 {
                for dx in 0..4 {
                    let i = ((y * 4 + dy) * photo.width + x * 4 + dx) * 3;
                    let [r, g, b] = [0, 1, 2].map(|c| f64::from(photo.pixels[i + c]));
                    let luma = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255.0;
                    let t = ((luma - 0.4) / 0.6).clamp(0.0, 1.0);
                    sum += t * t * (3.0 - 2.0 * t);
                }
            }
            gain.push((64.0 + 191.0 * sum / 16.0).round() as u8);
        }
    }
    (width, height, gain)
}

/// The levels of the 6 × 7 × 6 color cube that [`gradient_gif`] draws in: 252 colors.
const CUBE: [&[u8]; 3] = [
    &[0, 51, 102, 153, 204, 255],
    &[0, 42, 85, 128, 170, 213, 255],
    &[0, 51, 102, 153, 204, 255],
];

/// The nearest level of `levels` to `value`.
fn nearest_level(levels: &[u8], value: f64) -> u8 {
    *levels
        .iter()
        .min_by(|a, b| {
            let d = |l: &&u8| (f64::from(**l) - value).abs();
            d(a).total_cmp(&d(b))
        })
        .expect("not empty")
}

/// An animated GIF of `frames` frames, `width` × `height`, as a naive encoder writes it (#252):
/// every frame whole, in a global palette of a 6 × 7 × 6 color cube. Each frame is a smooth
/// gradient of many more colors than the cube has, with a white 1/4-high square moving over it.
/// With `dither`, each frame is Floyd–Steinberg dithered into the cube, as most GIF encoders
/// do; without, each pixel is the nearest cube color (flat bands).
pub fn gradient_gif(width: u16, height: u16, frames: usize, dither: bool) -> Vec<u8> {
    let (w, h) = (usize::from(width), usize::from(height));
    let palette: Vec<u8> = CUBE[0]
        .iter()
        .flat_map(|&r| {
            CUBE[1]
                .iter()
                .flat_map(move |&g| CUBE[2].iter().flat_map(move |&b| [r, g, b]))
        })
        .collect();
    let index = |[r, g, b]: [u8; 3]| {
        let at = |c: usize, v: u8| CUBE[c].iter().position(|&l| l == v).expect("a level");
        ((at(0, r) * CUBE[1].len() + at(1, g)) * CUBE[2].len() + at(2, b)) as u8
    };
    let mut out = Vec::new();
    {
        let mut encoder = gif::Encoder::new(&mut out, width, height, &palette).unwrap();
        encoder.set_repeat(gif::Repeat::Infinite).unwrap();
        for n in 0..frames {
            let side = (h / 4).max(1);
            let left = n * (w - side) / (frames - 1).max(1);
            let mut pixels: Vec<[f64; 3]> = (0..w * h)
                .map(|i| {
                    let (x, y) = (i % w, i / w);
                    if (left..left + side).contains(&x) && (h / 4..h / 4 + side).contains(&y) {
                        return [255.0; 3];
                    }
                    let (fx, fy) = (x as f64 / w as f64, y as f64 / h as f64);
                    [
                        40.0 + 180.0 * fx,
                        30.0 + 190.0 * fy,
                        200.0 - 120.0 * (fx + fy) / 2.0,
                    ]
                })
                .collect();
            let mut indices = Vec::with_capacity(w * h);
            for y in 0..h {
                for x in 0..w {
                    let old = pixels[y * w + x];
                    let new: [u8; 3] =
                        std::array::from_fn(|c| nearest_level(CUBE[c], old[c].clamp(0.0, 255.0)));
                    indices.push(index(new));
                    if !dither {
                        continue;
                    }
                    let error: [f64; 3] = std::array::from_fn(|c| old[c] - f64::from(new[c]));
                    let mut spread = |dx: isize, dy: usize, weight: f64| {
                        let (nx, ny) = (x as isize + dx, y + dy);
                        if (0..w as isize).contains(&nx) && ny < h {
                            let p = &mut pixels[ny * w + nx as usize];
                            for c in 0..3 {
                                p[c] += error[c] * weight;
                            }
                        }
                    };
                    spread(1, 0, 7.0 / 16.0);
                    spread(-1, 1, 3.0 / 16.0);
                    spread(0, 1, 5.0 / 16.0);
                    spread(1, 1, 1.0 / 16.0);
                }
            }
            let frame = gif::Frame {
                delay: 10,
                width,
                height,
                buffer: indices.into(),
                ..gif::Frame::default()
            };
            encoder.write_frame(&frame).unwrap();
        }
    }
    out
}
