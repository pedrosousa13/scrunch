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
