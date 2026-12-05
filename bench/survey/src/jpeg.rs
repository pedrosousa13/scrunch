//! JPEG: the engine's jpegli (current, through `convert`) against pure-Rust encoders, each
//! through the engine's quality search.

use crate::common::Image;

/// A candidate JPEG encoder: the image, the quality, whether to subsample chroma (4:2:0) or
/// not (4:4:4).
pub struct Encoder {
    pub name: &'static str,
    pub run: fn(&Image, u8, bool) -> Option<Vec<u8>>,
}

pub const ENCODERS: [Encoder; 3] = [
    Encoder {
        name: "jpeg-encoder",
        run: jpeg_encoder,
    },
    Encoder {
        name: "mozjpeg-rs",
        run: mozjpeg_rs,
    },
    Encoder {
        name: "zenjpeg",
        run: crate::zen::zenjpeg,
    },
];

/// jpeg-encoder with optimized Huffman tables and progressive scans, its smallest output.
fn jpeg_encoder(image: &Image, quality: u8, subsample: bool) -> Option<Vec<u8>> {
    use jpeg_encoder::{ColorType, Encoder, SamplingFactor};
    let mut out = Vec::new();
    let mut encoder = Encoder::new(&mut out, quality);
    encoder.set_sampling_factor(if subsample {
        SamplingFactor::F_2_2
    } else {
        SamplingFactor::F_1_1
    });
    encoder.set_optimized_huffman_tables(true);
    encoder.set_progressive(true);
    let (w, h) = (
        u16::try_from(image.width).ok()?,
        u16::try_from(image.height).ok()?,
    );
    encoder.encode(&image.rgb(), w, h, ColorType::Rgb).ok()?;
    Some(out)
}

/// mozjpeg-rs at its maximum compression preset (progressive, trellis quantization).
fn mozjpeg_rs(image: &Image, quality: u8, subsample: bool) -> Option<Vec<u8>> {
    use mozjpeg_rs::{Encoder, Subsampling};
    Encoder::max_compression()
        .quality(quality)
        .subsampling(if subsample {
            Subsampling::S420
        } else {
            Subsampling::S444
        })
        .encode_rgb(&image.rgb(), image.width, image.height)
        .ok()
}
