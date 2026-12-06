//! Content classification (#6): the report names what the image shows, on labeled fixtures
//! (labels and sources in fixtures/README.md).
mod common;

use common::{SCREENSHOTS, fixture};
use scrunch_engine::{ContentKind, ImageFormat, OptimizeOptions, Quality, convert, optimize};

/// Fixtures besides the screenshots/ set, with their labels. A mixed image is labeled by what
/// covers most of it; a text-heavy one is a graphic.
const LABELED: [(&str, ContentKind); 9] = [
    ("screenshot.png", ContentKind::Graphic),
    ("mixed/article-with-photo.png", ContentKind::Graphic),
    ("mixed/card-over-photo.png", ContentKind::Graphic),
    ("photo.png", ContentKind::Photo),
    ("photo-12mp.jpg", ContentKind::Photo),
    ("photos/sky.jpg", ContentKind::Photo),
    ("photos/beach.jpg", ContentKind::Photo),
    ("mixed/photo-viewer.png", ContentKind::Photo),
    ("mixed/photo-caption.jpg", ContentKind::Photo),
];

/// The content the report names. No time budget left: classification does not depend on the
/// search.
fn content(input: Vec<u8>) -> Option<ContentKind> {
    let options = OptimizeOptions {
        quality: Quality::Balanced,
        time_budget_ms: Some(0),
        metadata: Default::default(),
        shrink_hdr: true,
        pure_rust_png: false,
        own_png_quantizer: false,
        pure_rust_webp: false,
        pure_rust_jpeg: false,
    };
    optimize(input, options).unwrap().report.content
}

fn labeled() -> Vec<(String, ContentKind)> {
    let screenshots = SCREENSHOTS.iter().flat_map(|(name, _, _)| {
        [1, 2].map(|scale| {
            (
                format!("screenshots/{name}@{scale}x.png"),
                ContentKind::Graphic,
            )
        })
    });
    LABELED
        .iter()
        .map(|(name, kind)| (name.to_string(), *kind))
        .chain(screenshots)
        .collect()
}

#[test]
fn every_labeled_fixture_is_reported_with_its_label() {
    let wrong: Vec<String> = labeled()
        .into_iter()
        .filter_map(|(name, label)| {
            let found = content(fixture(&name));
            (found != Some(label)).then(|| format!("{name}: {found:?}, labeled {label:?}"))
        })
        .collect();

    assert!(wrong.is_empty(), "misclassified: {wrong:#?}");
}

/// A screenshot saved as JPEG is still a graphic: the JPEG noise around text does not make it a
/// photo.
#[test]
fn a_screenshot_saved_as_jpeg_is_a_graphic() {
    for name in ["settings", "code", "chart"] {
        let png = fixture(&format!("screenshots/{name}@2x.png"));
        let options = OptimizeOptions {
            quality: Quality::Balanced,
            time_budget_ms: None,
            metadata: Default::default(),
            shrink_hdr: true,
            pure_rust_png: false,
            own_png_quantizer: false,
            pure_rust_webp: false,
            pure_rust_jpeg: false,
        };
        let jpeg = convert(png, ImageFormat::Jpeg, options).unwrap();

        assert_eq!(content(jpeg), Some(ContentKind::Graphic), "{name}");
    }
}
