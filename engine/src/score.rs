//! SSIMULACRA2 against one reference image, for many candidates.
//!
//! Images with alpha are scored the way the reference tool (libjxl's ssimulacra2) scores them:
//! composited over a dark and a light background, keeping the lower score, so an alpha error
//! costs as much as a color error. fast-ssim2 does this for RGBA input.

use std::borrow::Cow;
use std::sync::Arc;

use fast_ssim2::{PixelDescriptor, PixelSlice, Ssimulacra2Config, Ssimulacra2Reference};
use moxcms::{ColorProfile, Transform8BitExecutor, TransformOptions};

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

/// Converts pixels in the colors of an ICC profile to sRGB, the colors SSIMULACRA2 takes (#10).
/// Scored as they are, values in a wider gamut (Display P3, Adobe RGB) look closer than they
/// are: the same step in the values is a larger step in color.
struct ToSrgb {
    /// None when the pixels are scored as they are.
    transform: Option<Arc<Transform8BitExecutor>>,
}

impl ToSrgb {
    /// Leaves the pixels as they are when there is no profile, moxcms cannot read or use it,
    /// or it is sRGB already (it leaves a grid of colors as they are): then scoring costs
    /// nothing extra. A bad profile is never an error.
    fn new(profile: Option<&[u8]>, layout: Layout) -> Self {
        Self {
            transform: profile.and_then(|profile| Self::transform(profile, layout)),
        }
    }

    fn transform(profile: &[u8], layout: Layout) -> Option<Arc<Transform8BitExecutor>> {
        let source = ColorProfile::new_from_slice(profile).ok()?;
        let cms_layout = match layout {
            Layout::Rgb => moxcms::Layout::Rgb,
            Layout::Rgba => moxcms::Layout::Rgba,
        };
        let options = TransformOptions::default();
        let transform = source
            .create_transform_8bit(cms_layout, &ColorProfile::new_srgb(), cms_layout, options)
            .ok()?;
        // Every 17th value of each channel, in the layout's channel count.
        let grid: Vec<u8> = (0..16 * 16 * 16)
            .flat_map(|i: u32| {
                let [r, g, b] = [i / 256, i / 16 % 16, i % 16].map(|c| (c * 17) as u8);
                [r, g, b, 255].into_iter().take(layout.channels())
            })
            .collect();
        let mut converted = vec![0; grid.len()];
        transform.transform(&grid, &mut converted).ok()?;
        let unchanged = grid
            .iter()
            .zip(&converted)
            .all(|(a, b)| a.abs_diff(*b) <= 1);
        (!unchanged).then_some(transform)
    }

    /// The pixels in sRGB: borrowed as they are, or converted. None when the conversion fails.
    fn apply<'p>(&self, pixels: &'p [u8]) -> Option<Cow<'p, [u8]>> {
        let Some(transform) = &self.transform else {
            return Some(Cow::Borrowed(pixels));
        };
        let mut out = vec![0; pixels.len()];
        transform.transform(pixels, &mut out).ok()?;
        Some(Cow::Owned(out))
    }
}

/// The reference side of SSIMULACRA2, computed once and reused for every trial.
pub(crate) struct Scorer {
    reference: Ssimulacra2Reference,
    layout: Layout,
    width: u32,
    height: u32,
    /// When the image has a color profile other than sRGB, the reference and every candidate
    /// are scored in sRGB.
    to_srgb: ToSrgb,
}

impl Scorer {
    /// `profile` is the image's ICC profile, which reference and candidates share. None when
    /// the budget runs out first, or the metric cannot take the image.
    pub fn new(
        pixels: &[u8],
        layout: Layout,
        width: u32,
        height: u32,
        profile: Option<&[u8]>,
        deadline: &Deadline,
    ) -> Option<Self> {
        let to_srgb = ToSrgb::new(profile, layout);
        let pixels = to_srgb.apply(pixels)?;
        let slice = slice(&pixels, layout, width, height)?;
        let config = Ssimulacra2Config::default().with_stop(deadline);
        let reference = Ssimulacra2Reference::new_with_config(&slice, &config).ok()?;
        Some(Self {
            reference,
            layout,
            width,
            height,
            to_srgb,
        })
    }

    /// A scorer for 8-bit RGBA pixels, in the layout [`Layout::of`] picks.
    pub fn for_rgba(
        rgba: &[u8],
        width: u32,
        height: u32,
        profile: Option<&[u8]>,
        deadline: &Deadline,
    ) -> Option<Self> {
        let layout = Layout::of(rgba);
        Self::new(&layout.pack(rgba), layout, width, height, profile, deadline)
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
        let dbg = std::env::var_os("DBG57").is_some() && std::thread::current().name().is_some_and(|n| (n.contains("webp_and_avif") || n.contains("measure57")));
        let t = std::time::Instant::now();
        let pixels = self.to_srgb.apply(pixels)?;
        if dbg { eprintln!("D57        to_srgb {:?} transform {}", t.elapsed(), self.to_srgb.transform.is_some()); }
        let slice = slice(&pixels, self.layout, self.width, self.height)?;
        let config = Ssimulacra2Config::default().with_stop(deadline);
        let t = std::time::Instant::now();
        let r = self.reference.compare_with_config(&slice, &config).ok();
        if dbg { eprintln!("D57        compare {:?} -> {r:?}", t.elapsed()); }
        r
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

#[cfg(test)]
mod tests {
    use super::{Layout, Scorer, ToSrgb};
    use crate::budget::Deadline;

    /// A 64 × 64 gradient and a copy with every value moved by up to 6.
    fn pair() -> (Vec<u8>, Vec<u8>) {
        let reference: Vec<u8> = (0..64 * 64 * 3).map(|i| (i * 7 % 256) as u8).collect();
        let candidate = reference
            .iter()
            .enumerate()
            .map(|(i, &v)| v.saturating_add((i % 7) as u8))
            .collect();
        (reference, candidate)
    }

    fn score(profile: Option<&[u8]>) -> f64 {
        let (reference, candidate) = pair();
        let deadline = Deadline::new(None);
        let scorer = Scorer::new(&reference, Layout::Rgb, 64, 64, profile, &deadline).unwrap();
        scorer.score(&candidate, &deadline).unwrap()
    }

    #[test]
    fn a_profile_that_cannot_be_read_scores_the_values_as_they_are() {
        let mut truncated = moxcms::ColorProfile::new_display_p3().encode().unwrap();
        truncated.truncate(200);
        for bad in [&b"not a profile"[..], &[0; 132], &truncated] {
            assert!(ToSrgb::new(Some(bad), Layout::Rgb).transform.is_none());
            assert_eq!(score(Some(bad)), score(None));
        }
    }

    #[test]
    fn an_srgb_profile_costs_nothing() {
        let srgb = moxcms::ColorProfile::new_srgb().encode().unwrap();

        assert!(ToSrgb::new(Some(&srgb), Layout::Rgb).transform.is_none());
        assert_eq!(score(Some(&srgb)), score(None));
    }

    #[test]
    fn a_wide_gamut_profile_is_scored_in_srgb() {
        let p3 = moxcms::ColorProfile::new_display_p3().encode().unwrap();

        assert!(ToSrgb::new(Some(&p3), Layout::Rgb).transform.is_some());
        assert!(ToSrgb::new(Some(&p3), Layout::Rgba).transform.is_some());
        assert_ne!(score(Some(&p3)), score(None));
    }
}
