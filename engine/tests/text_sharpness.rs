//! Text stays sharp (#6): on the text-heavy fixtures, WebP and AVIF outputs meet the quality
//! target, scored independently of the engine.
mod common;

use common::{decode_rgb, fixture, ssimulacra2};
use scrunch_engine::{
    BALANCED_SCORE, ImageFormat, OptimizeOptions, Quality, SMALLEST_SCORE, convert,
};

/// Screenshots full of text and the text-heavy card over a photo, all graphics (lossless WebP),
/// and a photo with a caption over it, a photo (lossy WebP).
const TEXT_HEAVY: [&str; 5] = [
    "screenshots/code@2x.png",
    "screenshots/article@2x.png",
    "screenshots/settings@1x.png",
    "mixed/card-over-photo.png",
    "mixed/photo-caption.jpg",
];

#[test]
#[cfg_attr(not(target_os = "macos"), ignore = "needs sips, which is macOS-only")]
fn webp_and_avif_outputs_of_text_meet_the_target() {
    let mut misses = Vec::new();
    for name in TEXT_HEAVY {
        let input = fixture(name);
        let before = decode_rgb(&input);
        for format in [ImageFormat::WebP, ImageFormat::Avif] {
            for (quality, target) in [
                (Quality::Balanced, BALANCED_SCORE),
                (Quality::Smallest, SMALLEST_SCORE),
            ] {
                let options = OptimizeOptions {
                    quality,
                    time_budget_ms: None,
                    metadata: Default::default(),
                    shrink_hdr: true,
                    pure_rust_png: false,
                    own_png_quantizer: false,
                    pure_rust_webp: false,
                    pure_rust_jpeg: false,
                };
                let output = convert(input.clone(), format, options).unwrap();
                // A different SSIMULACRA2 implementation from the engine's: allow a little
                // disagreement.
                let score = ssimulacra2(&before, &decode_rgb(&output));
                if score < target - 2.0 {
                    misses.push(format!("{name} {format:?} {quality:?}: {score:.1}"));
                }
            }
        }
    }
    assert!(misses.is_empty(), "below the target: {misses:#?}");
}
