//! SSIMULACRA2 against one reference image, for many candidates.

use fast_ssim2::{PixelDescriptor, PixelSlice, Ssimulacra2Config, Ssimulacra2Reference};
use quantette::deps::palette::Srgb;
use quantette::deps::palette::cast::into_component_slice;

use crate::budget::Deadline;

/// The reference side of SSIMULACRA2, computed once and reused for every trial.
pub(crate) struct Scorer {
    reference: Ssimulacra2Reference,
    width: u32,
    height: u32,
}

impl Scorer {
    /// None when the budget runs out first, or the metric cannot take the image.
    pub fn new(pixels: &[Srgb<u8>], width: u32, height: u32, deadline: &Deadline) -> Option<Self> {
        let slice = slice(pixels, width, height)?;
        let config = Ssimulacra2Config::default().with_stop(deadline);
        let reference = Ssimulacra2Reference::new_with_config(&slice, &config).ok()?;
        Some(Self {
            reference,
            width,
            height,
        })
    }

    /// The score of `pixels` against the reference. None when the budget runs out first.
    pub fn score(&self, pixels: &[Srgb<u8>], deadline: &Deadline) -> Option<f64> {
        let slice = slice(pixels, self.width, self.height)?;
        let config = Ssimulacra2Config::default().with_stop(deadline);
        self.reference.compare_with_config(&slice, &config).ok()
    }
}

fn slice(pixels: &[Srgb<u8>], width: u32, height: u32) -> Option<PixelSlice<'_>> {
    let bytes: &[u8] = into_component_slice(pixels);
    PixelSlice::new(
        bytes,
        width,
        height,
        width as usize * 3,
        PixelDescriptor::RGB8_SRGB,
    )
    .ok()
}

/// SSIMULACRA2 for RGBA8 images, rows with no padding. When the reference has transparency,
/// both sides are composited over a dark and a light background and the lower score counts, so
/// an error in alpha shows on one of them.
pub(crate) struct RgbaScorer {
    /// The background and the reference composited over it; one entry with no background when
    /// the reference is opaque.
    sides: Vec<(Option<u8>, Scorer)>,
}

/// The backgrounds for images with transparency: 10% and 90% gray.
const BACKGROUNDS: [u8; 2] = [26, 230];

impl RgbaScorer {
    /// None when the budget runs out first, or the metric cannot take the image.
    pub fn new(rgba: &[u8], width: u32, height: u32, deadline: &Deadline) -> Option<Self> {
        let opaque = rgba.as_chunks::<4>().0.iter().all(|p| p[3] == 255);
        let backgrounds: Vec<Option<u8>> = if opaque {
            vec![None]
        } else {
            BACKGROUNDS.map(Some).to_vec()
        };
        let sides = backgrounds
            .into_iter()
            .map(|bg| {
                Some((
                    bg,
                    Scorer::new(&composite(rgba, bg), width, height, deadline)?,
                ))
            })
            .collect::<Option<_>>()?;
        Some(Self { sides })
    }

    /// The score of `rgba` against the reference. None when the budget runs out first.
    pub fn score(&self, rgba: &[u8], deadline: &Deadline) -> Option<f64> {
        self.sides
            .iter()
            .map(|(bg, scorer)| scorer.score(&composite(rgba, *bg), deadline))
            .try_fold(f64::INFINITY, |low, score| Some(low.min(score?)))
    }
}

/// RGBA8 over a gray background, or just its color channels with no background.
fn composite(rgba: &[u8], background: Option<u8>) -> Vec<Srgb<u8>> {
    let over = |c: u8, a: u8| match background {
        None => c,
        Some(bg) => {
            let (c, a, bg) = (u32::from(c), u32::from(a), u32::from(bg));
            ((c * a + bg * (255 - a) + 127) / 255) as u8
        }
    };
    rgba.as_chunks::<4>()
        .0
        .iter()
        .map(|&[r, g, b, a]| Srgb::new(over(r, a), over(g, a), over(b, a)))
        .collect()
}
