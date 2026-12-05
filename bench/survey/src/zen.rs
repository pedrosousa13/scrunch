//! The calls into the imazen pure-Rust codecs (zenquant, zenflate, zenjpeg, zenwebp).

use crate::common::Image;
use crate::png_quant::Quantized;

/// zenquant at its best quality. It has no public dithering switch, so dithered trials are left
/// out (None) and its search is plain palettes only.
pub fn zenquant(image: &Image, size: u16, dither: bool) -> Option<Quantized> {
    if dither {
        return None;
    }
    let pixels: Vec<zenquant::RGBA<u8>> = image
        .rgba
        .as_chunks::<4>()
        .0
        .iter()
        .map(|p| zenquant::RGBA::new(p[0], p[1], p[2], p[3]))
        .collect();
    let config =
        zenquant::QuantizeConfig::new(zenquant::OutputFormat::Png).with_max_colors(u32::from(size));
    let result = zenquant::quantize_rgba(
        &pixels,
        image.width as usize,
        image.height as usize,
        &config,
    )
    .ok()?;
    Some(Quantized {
        palette: result.palette_rgba().to_vec(),
        indices: result.indices().to_vec(),
    })
}

/// A zlib stream at zenflate's effort `effort` (0 to 200; 12 is libdeflate's top level).
pub fn zenflate_zlib(raw: &[u8], effort: u32) -> Option<Vec<u8>> {
    zenflate::zlib_compress(raw, zenflate::CompressionLevel::new(effort)).ok()
}

/// zenjpeg, progressive, with the chroma subsampling given.
pub fn zenjpeg(image: &Image, quality: u8, subsample: bool) -> Option<Vec<u8>> {
    use zenjpeg::encoder::{ChromaSubsampling, EncoderConfig, PixelLayout, Unstoppable};
    let subsampling = if subsample {
        ChromaSubsampling::Quarter
    } else {
        ChromaSubsampling::None
    };
    let config = EncoderConfig::ycbcr(f32::from(quality), subsampling);
    let mut encoder = config
        .encode_from_bytes(image.width, image.height, PixelLayout::Rgb8Srgb)
        .ok()?;
    encoder.push_packed(&image.rgb(), Unstoppable).ok()?;
    encoder.finish().ok()
}

/// zenwebp lossy at `method` (0 fast to 6 best).
pub fn zenwebp_lossy(image: &Image, quality: u8, method: u8) -> Option<Vec<u8>> {
    use zenwebp::{EncodeRequest, LossyConfig, PixelLayout};
    let config = LossyConfig::new()
        .with_quality(f32::from(quality))
        .with_method(method);
    EncodeRequest::lossy(
        &config,
        &image.rgba,
        PixelLayout::Rgba8,
        image.width,
        image.height,
    )
    .encode()
    .ok()
}

/// zenwebp lossless at `method` (0 fast to 6 best), quality 100.
pub fn zenwebp_lossless(image: &Image, method: u8) -> Option<Vec<u8>> {
    use zenwebp::{EncodeRequest, LosslessConfig, PixelLayout};
    let config = LosslessConfig::new()
        .with_quality(100.0)
        .with_method(method);
    EncodeRequest::lossless(
        &config,
        &image.rgba,
        PixelLayout::Rgba8,
        image.width,
        image.height,
    )
    .encode()
    .ok()
}
