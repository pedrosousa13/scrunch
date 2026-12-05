//! Pure-Rust PNG compression (#183): with zenflate as oxipng's deflate back end, every PNG the
//! engine writes is byte-identical to the one C libdeflate writes.
mod common;

use common::{SCREENSHOTS, fixture};

/// Every PNG fixture.
fn png_fixtures() -> Vec<(String, Vec<u8>)> {
    let mut names: Vec<String> = [
        "screenshot.png",
        "photo.png",
        "mixed/article-with-photo.png",
        "mixed/card-over-photo.png",
        "mixed/photo-viewer.png",
    ]
    .map(String::from)
    .to_vec();
    for (name, _, _) in SCREENSHOTS {
        names.push(format!("screenshots/{name}@1x.png"));
        names.push(format!("screenshots/{name}@2x.png"));
    }
    names
        .into_iter()
        .map(|name| {
            let bytes = fixture(&name);
            (name, bytes)
        })
        .collect()
}

/// oxipng on `input` at preset `preset` and deflate level `level`, with C libdeflate or zenflate.
fn oxipng_at(input: &[u8], preset: u8, level: u8, zenflate: bool) -> Vec<u8> {
    let mut opts = oxipng::Options::from_preset(preset);
    opts.deflater = if zenflate {
        oxipng::Deflater::Zenflate { compression: level }
    } else {
        oxipng::Deflater::Libdeflater { compression: level }
    };
    oxipng::optimize_from_memory(input, &opts).unwrap()
}

/// The presets and levels the engine runs: the first tier's preset 0 at level 3, and the final
/// search's preset 2 at each level of its ladder. Preset 2 also runs the filter trials, at the
/// level oxipng picks from the main one.
const ENGINE_RUNS: [(u8, u8); 4] = [(0, 3), (2, 5), (2, 8), (2, 11)];

#[test]
fn zenflate_writes_the_same_png_as_libdeflate_at_every_level_the_engine_uses() {
    for (name, input) in png_fixtures() {
        for (preset, level) in ENGINE_RUNS {
            let libdeflate = oxipng_at(&input, preset, level, false);
            let zenflate = oxipng_at(&input, preset, level, true);
            assert!(
                libdeflate == zenflate,
                "{name}, preset {preset}, level {level}: {} bytes with libdeflate, {} with zenflate",
                libdeflate.len(),
                zenflate.len()
            );
        }
    }
}
