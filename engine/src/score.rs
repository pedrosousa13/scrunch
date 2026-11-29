//! SSIMULACRA2 against one reference image, for many candidates.
//!
//! Images with alpha are scored the way the reference tool (libjxl's ssimulacra2) scores them:
//! composited over a dark and a light background, keeping the lower score, so an alpha error
//! costs as much as a color error. fast-ssim2 does this for RGBA input.

use std::borrow::Cow;

use fast_ssim2::{PixelDescriptor, PixelSlice, Ssimulacra2Config, Ssimulacra2Reference};

use crate::budget::Deadline;

/// How the pixels are laid out: 8-bit sRGB, 3 bytes per pixel, or 4 with straight alpha.
#[derive(Clone, Copy)]
pub(crate) enum Layout {
    Rgb,
    Rgba,
}

impl Layout {
    /// The layout to score 8-bit RGBA pixels in: Rgb when every pixel is opaque, so the metric
    /// skips the two alpha backgrounds.
    pub fn of(rgba: &[u8]) -> Self {
        if rgba.as_chunks::<4>().0.iter().all(|p| p[3] == 255) {
            Layout::Rgb
        } else {
            Layout::Rgba
        }
    }

    fn channels(self) -> usize {
        match self {
            Layout::Rgb => 3,
            Layout::Rgba => 4,
        }
    }

    /// 8-bit RGBA pixels in this layout: unchanged for Rgba, without the alpha for Rgb.
    pub fn pack(self, rgba: &[u8]) -> Cow<'_, [u8]> {
        match self {
            Layout::Rgb => Cow::Owned(
                rgba.as_chunks::<4>()
                    .0
                    .iter()
                    .flat_map(|&[r, g, b, _]| [r, g, b])
                    .collect(),
            ),
            Layout::Rgba => Cow::Borrowed(rgba),
        }
    }

    fn descriptor(self) -> PixelDescriptor {
        match self {
            Layout::Rgb => PixelDescriptor::RGB8_SRGB,
            Layout::Rgba => PixelDescriptor::RGBA8_SRGB,
        }
    }
}

/// The reference side of SSIMULACRA2, computed once and reused for every trial.
pub(crate) struct Scorer {
    reference: Ssimulacra2Reference,
    layout: Layout,
    width: u32,
    height: u32,
}

impl Scorer {
    /// None when the budget runs out first, or the metric cannot take the image.
    pub fn new(
        pixels: &[u8],
        layout: Layout,
        width: u32,
        height: u32,
        deadline: &Deadline,
    ) -> Option<Self> {
        let slice = slice(pixels, layout, width, height)?;
        let config = Ssimulacra2Config::default().with_stop(deadline);
        let reference = Ssimulacra2Reference::new_with_config(&slice, &config).ok()?;
        Some(Self {
            reference,
            layout,
            width,
            height,
        })
    }

    /// A scorer for 8-bit RGBA pixels, in the layout [`Layout::of`] picks.
    pub fn for_rgba(rgba: &[u8], width: u32, height: u32, deadline: &Deadline) -> Option<Self> {
        let layout = Layout::of(rgba);
        Self::new(&layout.pack(rgba), layout, width, height, deadline)
    }

    /// Whether the reference is scored without alpha: every pixel of it is opaque.
    pub fn opaque(&self) -> bool {
        matches!(self.layout, Layout::Rgb)
    }

    /// The score of 8-bit RGBA pixels against the reference, in the reference's layout: an
    /// opaque reference ignores the candidate's alpha. None when the budget runs out first.
    pub fn score_rgba(&self, rgba: &[u8], deadline: &Deadline) -> Option<f64> {
        self.score(&self.layout.pack(rgba), deadline)
    }

    /// The score of `pixels`, in the reference's layout, against the reference. None when the
    /// budget runs out first.
    pub fn score(&self, pixels: &[u8], deadline: &Deadline) -> Option<f64> {
        let slice = slice(pixels, self.layout, self.width, self.height)?;
        let config = Ssimulacra2Config::default().with_stop(deadline);
        self.reference.compare_with_config(&slice, &config).ok()
    }
}

fn slice(pixels: &[u8], layout: Layout, width: u32, height: u32) -> Option<PixelSlice<'_>> {
    PixelSlice::new(
        pixels,
        width,
        height,
        width as usize * layout.channels(),
        layout.descriptor(),
    )
    .ok()
}
