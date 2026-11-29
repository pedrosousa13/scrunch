//! The realistic screenshot fixtures (#29) are what the README says: each window at 1x and at
//! exactly twice that, opaque, so the lossy PNG search can take them.
mod common;

use common::{SCREENSHOTS, decode_rgb, fixture, ssimulacra2};
use scrunch_engine::{Candidate, decode, palette_trial};

#[test]
fn every_screenshot_fixture_is_its_window_at_1x_and_2x_and_opaque() {
    for (name, width, height) in SCREENSHOTS {
        for scale in [1, 2] {
            let file = format!("screenshots/{name}@{scale}x.png");
            let image = decode(fixture(&file)).unwrap();
            assert_eq!(
                (image.width, image.height),
                (width * scale, height * scale),
                "{file}"
            );
            assert!(
                image.rgba.chunks(4).all(|p| p[3] == 255),
                "{file} is not opaque"
            );
        }
    }
}

/// The benchmark's palette trial (#29) writes a palette PNG of at most the asked size, and the
/// score it reports agrees with an independent SSIMULACRA2.
#[test]
fn palette_trial_writes_at_most_the_asked_colors_and_scores_them() {
    let input = fixture("screenshots/settings@1x.png");
    for dither in [false, true] {
        let Candidate { bytes, score } = palette_trial(&input, 32, dither).unwrap();
        let decoder = png::Decoder::new(std::io::Cursor::new(&bytes));
        let reader = decoder.read_info().unwrap();
        let palette = reader.info().palette.as_ref().map(|p| p.len() / 3);
        assert!(
            palette.is_some_and(|colors| colors <= 32),
            "palette {palette:?}"
        );
        let independent = ssimulacra2(&decode_rgb(&input), &decode_rgb(&bytes));
        // The two implementations differ by up to about 0.7 on dithered output.
        assert!(
            (score - independent).abs() < 1.0,
            "dither {dither}: engine {score}, independent {independent}"
        );
    }
}
