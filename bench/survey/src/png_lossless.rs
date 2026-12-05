//! Lossless PNG: oxipng with libdeflate (current) against pure-Rust deflate back ends.
//!
//! oxipng itself is pure Rust (MIT); the C part is libdeflate, its deflate back end. The
//! candidates keep oxipng's reductions and filter choice and change only the deflate stream:
//! oxipng's own zopfli back end, and the current output's scanlines deflated again with zenflate
//! and with miniz_oxide. The png crate's encoder is the from-scratch baseline: no reductions,
//! adaptive filter, its best compression.

use std::num::NonZeroU64;
use std::time::Duration;

use crate::common::{Image, timed};

pub struct Output {
    pub bytes: usize,
    pub time: Duration,
}

/// The current encoder: what the engine runs at Lossless (`oxipng` level 2, libdeflate).
pub fn oxipng_libdeflate(png: &[u8]) -> Option<Output> {
    let (out, time) = timed(|| oxipng::optimize_from_memory(png, &oxipng::Options::from_preset(2)));
    Some(Output {
        bytes: out.ok()?.len(),
        time,
    })
}

/// oxipng level 2 with its zopfli back end, at 5 iterations (zopfli advises 5 for files of
/// several MB; its default, 15, takes minutes on the photos).
pub fn oxipng_zopfli(png: &[u8]) -> Option<Output> {
    let mut options = oxipng::Options::from_preset(2);
    options.deflater = oxipng::Deflater::Zopfli(oxipng::ZopfliOptions {
        iteration_count: NonZeroU64::new(5)?,
        ..Default::default()
    });
    let (out, time) = timed(|| oxipng::optimize_from_memory(png, &options));
    Some(Output {
        bytes: out.ok()?.len(),
        time,
    })
}

/// The current output, with its image data: the zlib stream as written and the raw (filtered)
/// scanlines it inflates to. The deflate back ends are compared on these scanlines, so the
/// reductions and the filter choice stay oxipng's.
pub struct Current {
    pub png: Vec<u8>,
    pub zlib: Vec<u8>,
    pub raw: Vec<u8>,
}

pub fn current(png: &[u8]) -> Option<Current> {
    let png = oxipng::optimize_from_memory(png, &oxipng::Options::from_preset(2)).ok()?;
    let (_, zlib, _) = split_idat(&png)?;
    let raw = miniz_oxide::inflate::decompress_to_vec_zlib(&zlib).ok()?;
    Some(Current { png, zlib, raw })
}

/// The size of `current.png` with its image data replaced by `zlib`.
pub fn size_with(current: &Current, zlib: &[u8]) -> usize {
    current.png.len() - current.zlib.len() + zlib.len()
}

#[cfg(test)]
/// `png` with its image data inflated and deflated again by `deflate`, chunks unchanged.
pub fn recompress_only(png: &[u8], deflate: impl Fn(&[u8]) -> Option<Vec<u8>>) -> Option<Vec<u8>> {
    let (before, data, after) = split_idat(png)?;
    let raw = miniz_oxide::inflate::decompress_to_vec_zlib(&data).ok()?;
    let zlib = deflate(&raw)?;
    Some(join_idat(before, &zlib, after))
}

/// libdeflate (C, through libdeflater) at `level`: oxipng's back end. oxipng's level 2 uses
/// level 11.
pub fn libdeflate(raw: &[u8], level: i32) -> Option<Vec<u8>> {
    let level = libdeflater::CompressionLvl::new(level).ok()?;
    let mut compressor = libdeflater::Compressor::new(level);
    let mut out = vec![0; compressor.zlib_compress_bound(raw.len())];
    let n = compressor.zlib_compress(raw, &mut out).ok()?;
    out.truncate(n);
    Some(out)
}

/// zenflate in its libdeflate mode, which its documentation says is byte-identical to C
/// libdeflate at the same level.
pub fn zenflate_libdeflate(raw: &[u8], level: u32) -> Option<Vec<u8>> {
    zenflate::zlib_compress(raw, zenflate::CompressionLevel::libdeflate(level)).ok()
}

/// zenflate at an effort (0 to 200): 30 is its near-optimal parser, 31 and up its zopfli-style
/// full-optimal parser.
pub fn zenflate_effort(raw: &[u8], effort: u32) -> Option<Vec<u8>> {
    crate::zen::zenflate_zlib(raw, effort)
}

pub fn zenflate_max(raw: &[u8]) -> Option<Vec<u8>> {
    zenflate_effort(raw, 30)
}

pub fn miniz_max(raw: &[u8]) -> Option<Vec<u8>> {
    Some(miniz_oxide::deflate::compress_to_vec_zlib(raw, 10))
}

/// The png crate's encoder: 8-bit RGBA or RGB as decoded, adaptive filter, best compression.
pub fn png_crate(image: &Image) -> Option<Output> {
    let (out, time) = timed(|| {
        let opaque = image.opaque();
        let data = if opaque {
            image.rgb()
        } else {
            image.rgba.clone()
        };
        let mut out = Vec::new();
        let mut encoder = png::Encoder::new(&mut out, image.width, image.height);
        encoder.set_color(if opaque {
            png::ColorType::Rgb
        } else {
            png::ColorType::Rgba
        });
        encoder.set_depth(png::BitDepth::Eight);
        encoder.set_compression(png::Compression::High);
        encoder.set_filter(png::Filter::Adaptive);
        let mut writer = encoder.write_header().ok()?;
        writer.write_image_data(&data).ok()?;
        writer.finish().ok()?;
        Some(out)
    });
    Some(Output {
        bytes: out?.len(),
        time,
    })
}

/// The chunks before the first IDAT, the concatenated IDAT data, and the chunks after the last.
fn split_idat(png: &[u8]) -> Option<(&[u8], Vec<u8>, &[u8])> {
    let mut pos = 8;
    let (mut first, mut end) = (None, 0);
    let mut data = Vec::new();
    while pos + 12 <= png.len() {
        let len = u32::from_be_bytes(png[pos..pos + 4].try_into().ok()?) as usize;
        let kind = &png[pos + 4..pos + 8];
        let next = pos + 12 + len;
        if kind == b"IDAT" {
            first.get_or_insert(pos);
            data.extend_from_slice(png.get(pos + 8..pos + 8 + len)?);
            end = next;
        }
        pos = next;
    }
    let first = first?;
    Some((&png[..first], data, &png[end..]))
}

#[cfg(test)]
fn join_idat(before: &[u8], zlib: &[u8], after: &[u8]) -> Vec<u8> {
    let mut out = before.to_vec();
    out.extend_from_slice(&(zlib.len() as u32).to_be_bytes());
    let start = out.len();
    out.extend_from_slice(b"IDAT");
    out.extend_from_slice(zlib);
    let crc = crc32(&out[start..]);
    out.extend_from_slice(&crc.to_be_bytes());
    out.extend_from_slice(after);
    out
}

#[cfg(test)]
fn crc32(bytes: &[u8]) -> u32 {
    let mut crc = !0u32;
    for &b in bytes {
        crc ^= u32::from(b);
        for _ in 0..8 {
            crc = if crc & 1 != 0 {
                (crc >> 1) ^ 0xEDB8_8320
            } else {
                crc >> 1
            };
        }
    }
    !crc
}
