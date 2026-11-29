//! What an image shows (#6): a graphic (screenshot, UI, text, chart) or a photo. It decides the
//! encoder within a format, and the report names it.

use crate::ContentKind;

/// Graphics are drawn in few exact colors: backgrounds, panels and text cover most of the image
/// in a handful of them. Photos spread over thousands, even in a smooth sky. So the share of
/// sampled pixels in the 32 most common colors tells them apart. On the labeled fixtures it is
/// 0.58 or more for screenshots and text-heavy mixed images, and 0.16 or less for photos and
/// images that are mostly photo (fixtures/README.md).
const TOP_COLORS: usize = 32;
/// The coverage from which an image is a graphic: halfway across the gap on the fixtures.
const GRAPHIC_COVERAGE: f64 = 0.35;
/// About this many pixels are sampled, on a regular grid: about 2 ms on a 2880 × 1800 screenshot
/// on an M3 Pro.
const SAMPLES: usize = 250_000;

/// Classifies 8-bit pixels with `channels` (3 or 4) bytes each, rows with no padding.
pub(crate) fn classify(pixels: &[u8], channels: usize, width: u32, height: u32) -> ContentKind {
    let (width, height) = (width as usize, height as usize);
    let step = ((width * height / SAMPLES) as f64).sqrt().max(1.0) as usize;
    let mut samples: Vec<u32> = (0..height)
        .step_by(step)
        .flat_map(|y| {
            (0..width)
                .step_by(step)
                .map(move |x| (y * width + x) * channels)
        })
        .filter_map(|at| pixels.get(at..at + channels))
        .map(|p| u32::from_le_bytes([p[0], p[1], p[2], p.get(3).copied().unwrap_or(255)]))
        .collect();
    if samples.is_empty() {
        return ContentKind::Graphic;
    }
    samples.sort_unstable();
    let mut counts: Vec<usize> = samples.chunk_by(|a, b| a == b).map(<[u32]>::len).collect();
    counts.sort_unstable_by(|a, b| b.cmp(a));
    let covered: usize = counts.iter().take(TOP_COLORS).sum();
    if covered as f64 >= GRAPHIC_COVERAGE * samples.len() as f64 {
        ContentKind::Graphic
    } else {
        ContentKind::Photo
    }
}
