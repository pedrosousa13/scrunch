//! Lossy PNG: palette quantizers through the engine's palette search.
//!
//! Every quantizer goes through the same search as `engine/src/png_search.rs`: palette sizes 2
//! to 256, plain first, then Floyd–Steinberg dithered when no plain palette passes; 256 first,
//! then a binary search for the smallest size that meets the target. The winner is compressed
//! with oxipng at the engine's level (2). A fully transparent pixel stays fully transparent where
//! the quantizer allows it.

use std::time::Instant;

use crate::common::{Fixture, Image, Outcome, Scorer};

const PALETTE_SIZES: [u16; 12] = [2, 4, 8, 16, 24, 32, 48, 64, 96, 128, 192, 256];

/// A palette and one index per pixel.
pub struct Quantized {
    pub palette: Vec<[u8; 4]>,
    pub indices: Vec<u8>,
}

/// A quantizer: the image, the palette size, whether to dither. None when it cannot take the
/// image (no alpha support and the image has alpha).
pub type Quantize = fn(&Image, u16, bool) -> Option<Quantized>;

pub struct Quantizer {
    pub name: &'static str,
    pub alpha: bool,
    pub run: Quantize,
}

pub const QUANTIZERS: [Quantizer; 6] = [
    Quantizer {
        name: "libimagequant (current)",
        alpha: true,
        run: libimagequant,
    },
    Quantizer {
        name: "quantette (current, opaque only)",
        alpha: false,
        run: quantette,
    },
    Quantizer {
        name: "exoquant",
        alpha: true,
        run: exoquant,
    },
    Quantizer {
        name: "color_quant (NeuQuant)",
        alpha: true,
        run: neuquant,
    },
    Quantizer {
        name: "zenquant",
        alpha: true,
        run: zenquant,
    },
    Quantizer {
        name: "own quantizer (#184)",
        alpha: true,
        run: own,
    },
];

/// The engine's own quantizer (#184).
pub const OWN: usize = 5;
/// quantette, the engine's second quantizer on opaque images.
pub const QUANTETTE: usize = 1;

fn libimagequant(image: &Image, size: u16, dither: bool) -> Option<Quantized> {
    let pixels: Vec<imagequant::RGBA> = image
        .rgba
        .as_chunks::<4>()
        .0
        .iter()
        .map(|p| imagequant::RGBA::new(p[0], p[1], p[2], p[3]))
        .collect();
    let mut attr = imagequant::new();
    attr.set_max_colors(u32::from(size)).ok()?;
    attr.set_quality(0, 100).ok()?;
    let mut img = attr
        .new_image(pixels, image.width as usize, image.height as usize, 0.0)
        .ok()?;
    if image.rgba.as_chunks::<4>().0.iter().any(|p| p[3] == 0) {
        img.add_fixed_color(imagequant::RGBA::new(0, 0, 0, 0))
            .ok()?;
    }
    let mut result = attr.quantize(&mut img).ok()?;
    result
        .set_dithering_level(if dither { 1.0 } else { 0.0 })
        .ok()?;
    let (palette, indices) = result.remapped(&mut img).ok()?;
    Some(Quantized {
        palette: palette.iter().map(|c| [c.r, c.g, c.b, c.a]).collect(),
        indices,
    })
}

fn quantette(image: &Image, size: u16, dither: bool) -> Option<Quantized> {
    use quantette::dither::FloydSteinberg;
    use quantette::{ImageRef, PaletteSize, Pipeline, QuantizeMethod};
    if !image.opaque() {
        return None;
    }
    let pixels: Vec<quantette::deps::palette::Srgb<u8>> = image
        .rgba
        .as_chunks::<4>()
        .0
        .iter()
        .map(|p| quantette::deps::palette::Srgb::new(p[0], p[1], p[2]))
        .collect();
    let img = ImageRef::new(image.width, image.height, &pixels).ok()?;
    let (palette, indices) = Pipeline::new()
        .palette_size(PaletteSize::try_from(size).ok()?)
        .quantize_method(QuantizeMethod::kmeans())
        .ditherer(dither.then(FloydSteinberg::new))
        .parallel(true)
        .input_image(img)
        .output_srgb8_indexed_image()
        .into_parts();
    Some(Quantized {
        palette: palette
            .iter()
            .map(|c| [c.red, c.green, c.blue, 255])
            .collect(),
        indices,
    })
}

fn exoquant(image: &Image, size: u16, dither: bool) -> Option<Quantized> {
    use exoquant::{Color, convert_to_indexed, ditherer, optimizer};
    let pixels: Vec<Color> = image
        .rgba
        .as_chunks::<4>()
        .0
        .iter()
        .map(|p| Color::new(p[0], p[1], p[2], p[3]))
        .collect();
    let width = image.width as usize;
    let (palette, indices) = if dither {
        convert_to_indexed(
            &pixels,
            width,
            usize::from(size),
            &optimizer::KMeans,
            &ditherer::FloydSteinberg::new(),
        )
    } else {
        convert_to_indexed(
            &pixels,
            width,
            usize::from(size),
            &optimizer::KMeans,
            &ditherer::None,
        )
    };
    Some(Quantized {
        palette: palette.iter().map(|c| [c.r, c.g, c.b, c.a]).collect(),
        indices,
    })
}

/// NeuQuant has no dithering of its own; dithered trials are left out (None), so its search is
/// plain palettes only.
fn neuquant(image: &Image, size: u16, dither: bool) -> Option<Quantized> {
    if dither || size < 2 {
        return None;
    }
    // Sample factor 1 (every pixel), NeuQuant's best quality and slowest.
    let nq = color_quant::NeuQuant::new(1, usize::from(size), &image.rgba);
    let palette = nq
        .color_map_rgba()
        .as_chunks::<4>()
        .0
        .iter()
        .map(|c| [c[0], c[1], c[2], c[3]])
        .collect();
    let indices = image
        .rgba
        .as_chunks::<4>()
        .0
        .iter()
        .map(|p| nq.index_of(p) as u8)
        .collect();
    Some(Quantized { palette, indices })
}

fn own(image: &Image, size: u16, dither: bool) -> Option<Quantized> {
    let q = scrunch_engine::quantize(
        &image.rgba,
        image.width,
        image.height,
        size,
        dither,
        &enough::Unstoppable,
    )?;
    Some(Quantized {
        palette: q.palette,
        indices: q.indices,
    })
}

fn zenquant(image: &Image, size: u16, dither: bool) -> Option<Quantized> {
    crate::zen::zenquant(image, size, dither)
}

impl Quantized {
    pub fn rgba(&self) -> Vec<u8> {
        self.indices
            .iter()
            .flat_map(|&i| self.palette[usize::from(i)])
            .collect()
    }

    /// The PNG the engine would write: oxipng level 2 on the indexed image.
    pub fn encode(&self, width: u32, height: u32) -> Option<Vec<u8>> {
        let palette = self
            .palette
            .iter()
            .map(|c| oxipng::RGBA8::new(c[0], c[1], c[2], c[3]))
            .collect();
        let raw = oxipng::RawImage::new(
            width,
            height,
            oxipng::ColorType::Indexed { palette },
            oxipng::BitDepth::Eight,
            self.indices.clone(),
        )
        .ok()?;
        raw.create_optimized_png(&oxipng::Options::from_preset(2))
            .ok()
    }
}

/// The engine's palette search with `quantizer`. None when the quantizer cannot take the
/// image. When no palette passes, the output is the lossless PNG (`lossless` bytes), as in the
/// engine, reported as not passing.
pub fn search(
    fixture: &Fixture,
    scorer: &Scorer,
    target: f64,
    q: &Quantizer,
    lossless: usize,
) -> Option<Outcome> {
    if !q.alpha && !fixture.image.opaque() {
        return None;
    }
    let image = &fixture.image;
    let start = Instant::now();
    let trial = |size: u16, dither: bool| -> Option<(f64, Quantized)> {
        let quantized = (q.run)(image, size, dither)?;
        let score = scorer.score(&quantized.rgba());
        Some((score, quantized))
    };
    let mut best = None;
    for dither in [false, true] {
        let top = PALETTE_SIZES.len() - 1;
        let Some((score, quantized)) = trial(PALETTE_SIZES[top], dither) else {
            continue;
        };
        if score < target {
            continue;
        }
        best = Some((score, quantized, PALETTE_SIZES[top], dither));
        let (mut lo, mut hi) = (0, top);
        while lo < hi {
            let mid = (lo + hi) / 2;
            match trial(PALETTE_SIZES[mid], dither) {
                Some((score, quantized)) if score >= target => {
                    hi = mid;
                    best = Some((score, quantized, PALETTE_SIZES[mid], dither));
                }
                _ => lo = mid + 1,
            }
        }
        break;
    }
    let Some((score, quantized, size, dither)) = best else {
        return Some(Outcome {
            bytes: lossless,
            score: 100.0,
            setting: "lossless".into(),
            search: start.elapsed(),
            passed: false,
        });
    };
    let bytes = quantized.encode(image.width, image.height)?;
    Some(Outcome {
        bytes: bytes.len(),
        score,
        setting: format!("{size}{}", if dither { " dithered" } else { "" }),
        search: start.elapsed(),
        passed: true,
    })
}
