//! Colors stay correct in every output format (#10): Display P3 and Adobe RGB images, optimized
//! and converted to every format, look the same as the input once both are converted to sRGB
//! through their embedded profiles.
//!
//! The profiles come from moxcms, the color management system the test converts with, so no
//! profile file is copied into the repository.
mod common;

use moxcms::{
    Chromaticity, CicpProfile, ColorPrimaries, ColorProfile, Layout, MatrixCoefficients,
    ToneReprCurve, TransformOptions,
};
use scrunch_engine::{
    BALANCED_SCORE, ImageFormat, MetadataPolicy, OptimizeOptions, Quality, convert, optimize,
};

/// The scores come from two implementations; allow for rounding differences between them, as
/// the other quality tests do. The engine scores in sRGB too, so this is the only allowance.
const TOLERANCE: f64 = 0.5;

fn options(quality: Quality) -> OptimizeOptions {
    OptimizeOptions {
        quality,
        time_budget_ms: None,
        metadata: MetadataPolicy::default(),
        shrink_hdr: true,
        pure_rust_png: false,
        own_png_quantizer: false,
        pure_rust_webp: false,
        pure_rust_jpeg: false,
    }
}

/// 256 × 256 from the photo fixture: a red car on a gray road, with green trees and a blue sky,
/// colors far enough from gray that a wrong profile shows. RGB8.
fn pixels() -> Vec<u8> {
    let photo = common::decode_rgb(&common::fixture("photo.png"));
    let mut rgb = Vec::with_capacity(256 * 256 * 3);
    for y in 0..256 {
        let at = ((y + 600) * photo.width + 800) * 3;
        rgb.extend_from_slice(&photo.pixels[at..at + 256 * 3]);
    }
    rgb
}

/// A PNG of [`pixels`] with `profile` in an iCCP chunk.
fn png_with_profile(profile: &[u8]) -> Vec<u8> {
    let mut info = png::Info::with_size(256, 256);
    info.color_type = png::ColorType::Rgb;
    info.bit_depth = png::BitDepth::Eight;
    info.icc_profile = Some(profile.to_vec().into());
    let mut out = Vec::new();
    {
        let encoder = png::Encoder::with_info(&mut out, info).unwrap();
        let mut writer = encoder.write_header().unwrap();
        writer.write_image_data(&pixels()).unwrap();
    }
    out
}

/// RGB8 pixels and the embedded ICC profile, decoded independently of the engine. WebP with the
/// pure-Rust image-webp; AVIF through macOS ImageIO (`sips`), whose PNG carries the profile.
fn decode(bytes: &[u8]) -> (Vec<u8>, Option<Vec<u8>>) {
    if common::is_avif(bytes) {
        return decode(&without_cicp(&common::to_png_with_imageio(bytes)));
    }
    if common::is_webp(bytes) {
        let mut decoder = image_webp::WebPDecoder::new(std::io::Cursor::new(bytes)).unwrap();
        let icc = decoder.icc_profile().unwrap();
        let mut buf = vec![0; decoder.output_buffer_size().unwrap()];
        decoder.read_image(&mut buf).unwrap();
        let channels = if decoder.has_alpha() { 4 } else { 3 };
        let rgb = buf
            .chunks(channels)
            .flat_map(|p| [p[0], p[1], p[2]])
            .collect();
        return (rgb, icc);
    }
    let icc = if bytes.starts_with(b"\x89PNG") {
        let reader = png::Decoder::new(std::io::Cursor::new(bytes))
            .read_info()
            .unwrap();
        reader.info().icc_profile.as_ref().map(|p| p.to_vec())
    } else {
        let mut decoder =
            zune_jpeg::JpegDecoder::new(zune_jpeg::zune_core::bytestream::ZCursor::new(bytes));
        decoder.decode_headers().unwrap();
        decoder.icc_profile()
    };
    (common::decode_rgb(bytes).pixels, icc)
}

/// The PNG without its cICP chunk. ImageIO writes one for the AVIF's profile with a matrix
/// that PNG does not allow, so the png crate would refuse the file; the iCCP chunk next to it
/// describes the same colors.
fn without_cicp(png: &[u8]) -> Vec<u8> {
    let mut out = png[..8].to_vec();
    let mut at = 8;
    while at < png.len() {
        let len = u32::from_be_bytes(png[at..at + 4].try_into().unwrap()) as usize;
        if &png[at + 4..at + 8] != b"cICP" {
            out.extend_from_slice(&png[at..at + 12 + len]);
        }
        at += 12 + len;
    }
    out
}

/// The image's pixels in sRGB: converted through its embedded profile, or as they are when it
/// has none.
fn srgb(bytes: &[u8]) -> common::Rgb {
    let (rgb, icc) = decode(bytes);
    let profile = icc
        .map(|icc| ColorProfile::new_from_slice(&icc).expect("the profile parses"))
        .or_else(|| png_chunk_profile(bytes));
    let pixels = match profile {
        None => rgb,
        Some(source) => {
            let transform = source
                .create_transform_8bit(
                    Layout::Rgb,
                    &ColorProfile::new_srgb(),
                    Layout::Rgb,
                    TransformOptions::default(),
                )
                .unwrap();
            let mut out = vec![0; rgb.len()];
            transform.transform(&rgb, &mut out).unwrap();
            out
        }
    };
    common::Rgb {
        width: 256,
        height: 256,
        pixels,
    }
}

/// The colors a PNG with no ICC profile states with its other chunks, as a profile: cICP, or
/// gAMA and cHRM (PNG 3, 4.3). None when they say sRGB, or there are none.
fn png_chunk_profile(bytes: &[u8]) -> Option<ColorProfile> {
    if !bytes.starts_with(b"\x89PNG") {
        return None;
    }
    let reader = png::Decoder::new(std::io::Cursor::new(bytes))
        .read_info()
        .unwrap();
    let info = reader.info();
    if let Some(cicp) = info.coding_independent_code_points {
        if (cicp.color_primaries, cicp.transfer_function) == (1, 13) {
            return None;
        }
        return Some(ColorProfile::new_from_cicp(CicpProfile {
            color_primaries: cicp.color_primaries.try_into().unwrap(),
            transfer_characteristics: cicp.transfer_function.try_into().unwrap(),
            matrix_coefficients: MatrixCoefficients::Identity,
            full_range: true,
        }));
    }
    if info.icc_profile.is_some() || info.srgb.is_some() {
        return None;
    }
    if info.chrm_chunk.is_none() && info.gama_chunk.is_none() {
        return None;
    }
    let mut profile = ColorProfile::new_srgb();
    if let Some(c) = info.chrm_chunk {
        let xy = |(x, y): (png::ScaledFloat, png::ScaledFloat)| {
            Chromaticity::new(x.into_value(), y.into_value())
        };
        let primaries = ColorPrimaries {
            red: xy(c.red),
            green: xy(c.green),
            blue: xy(c.blue),
        };
        profile.update_rgb_colorimetry(xy(c.white).to_xyyb(), primaries);
    }
    if let Some(gamma) = info.gama_chunk {
        let curve = ToneReprCurve::Parametric(vec![1.0 / gamma.into_value()]);
        profile.red_trc = Some(curve.clone());
        profile.green_trc = Some(curve.clone());
        profile.blue_trc = Some(curve);
    }
    Some(profile)
}

/// A PNG of [`pixels`] whose colors are stated by `chunks` rather than an ICC profile.
fn png_with_chunks(chunks: &[Vec<u8>]) -> Vec<u8> {
    let mut info = png::Info::with_size(256, 256);
    info.color_type = png::ColorType::Rgb;
    info.bit_depth = png::BitDepth::Eight;
    let mut out = Vec::new();
    {
        let encoder = png::Encoder::with_info(&mut out, info).unwrap();
        let mut writer = encoder.write_header().unwrap();
        writer.write_image_data(&pixels()).unwrap();
    }
    common::png_with_chunks(&out, chunks)
}

/// The largest difference of any channel of any pixel.
fn max_difference(a: &common::Rgb, b: &common::Rgb) -> u8 {
    a.pixels
        .iter()
        .zip(&b.pixels)
        .map(|(x, y)| x.abs_diff(*y))
        .max()
        .unwrap()
}

fn inputs() -> Vec<(String, Vec<u8>)> {
    let mut inputs = Vec::new();
    for (name, profile) in [
        ("Display P3", ColorProfile::new_display_p3()),
        ("Adobe RGB", ColorProfile::new_adobe_rgb()),
    ] {
        let png = png_with_profile(&profile.encode().unwrap());
        // JPEG at its top quality, with the profile carried over.
        let jpeg = convert(png.clone(), ImageFormat::Jpeg, options(Quality::Lossless)).unwrap();
        inputs.push((format!("{name} PNG"), png));
        inputs.push((format!("{name} JPEG"), jpeg));
    }
    // PNGs with no ICC profile whose other chunks state wide-gamut colors: cICP with the
    // Display P3 primaries and the sRGB transfer, and gAMA with cHRM for the Adobe RGB
    // primaries.
    inputs.push((
        "cICP Display P3 PNG".into(),
        png_with_chunks(&[common::png_chunk(b"cICP", &[12, 13, 0, 1])]),
    ));
    let chrm: Vec<u8> = [31270u32, 32900, 64000, 33000, 21000, 71000, 15000, 6000]
        .iter()
        .flat_map(|v| v.to_be_bytes())
        .collect();
    inputs.push((
        "gAMA and cHRM Adobe RGB PNG".into(),
        png_with_chunks(&[
            common::png_chunk(b"gAMA", &45455u32.to_be_bytes()),
            common::png_chunk(b"cHRM", &chrm),
        ]),
    ));
    inputs
}

#[test]
#[cfg_attr(not(target_os = "macos"), ignore = "needs sips, which is macOS-only")]
fn lossy_outputs_in_every_format_look_the_same_in_srgb() {
    let mut misses = Vec::new();
    for (name, input) in inputs() {
        let reference = srgb(&input);
        let mut outputs = vec![(
            "optimized".to_string(),
            optimize(input.clone(), options(Quality::Balanced))
                .unwrap()
                .bytes,
        )];
        for format in [
            ImageFormat::Png,
            ImageFormat::Jpeg,
            ImageFormat::WebP,
            ImageFormat::Avif,
        ] {
            let output = convert(input.clone(), format, options(Quality::Balanced)).unwrap();
            outputs.push((format!("{format:?}"), output));
        }
        for (what, output) in outputs {
            let score = common::ssimulacra2(&reference, &srgb(&output));
            if score < BALANCED_SCORE - TOLERANCE {
                misses.push(format!("{name} {what}: {score:.3}"));
            }
        }
    }
    assert!(misses.is_empty(), "below the target in sRGB: {misses:#?}");
}

#[test]
fn lossless_outputs_are_identical_in_srgb() {
    let mut misses = Vec::new();
    for (name, input) in inputs() {
        let reference = srgb(&input);
        let mut outputs = vec![(
            "optimized".to_string(),
            optimize(input.clone(), options(Quality::Lossless))
                .unwrap()
                .bytes,
        )];
        for format in [ImageFormat::Png, ImageFormat::WebP] {
            let output = convert(input.clone(), format, options(Quality::Lossless)).unwrap();
            outputs.push((format!("{format:?}"), output));
        }
        for (what, output) in outputs {
            let difference = max_difference(&reference, &srgb(&output));
            if difference > 1 {
                misses.push(format!("{name} {what}: off by {difference}"));
            }
        }
    }
    assert!(misses.is_empty(), "not identical in sRGB: {misses:#?}");
}
