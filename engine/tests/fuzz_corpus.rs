//! Replays the committed fuzz corpus through the engine: every input must return, not panic.
//! The corpus has valid images too, so every encoder runs.
use scrunch_engine::{
    ImageFormat, MetadataPolicy, OptimizeOptions, Quality, convert, decode, optimize,
    optimize_fast, search_foreign_from_bytes,
};

#[test]
fn every_fuzz_corpus_input_returns_without_panicking() {
    let dir = concat!(env!("CARGO_MANIFEST_DIR"), "/fuzz/corpus/untrusted_input");
    let mut count = 0;
    // Inputs that converted to WebP and to AVIF.
    let mut encoded = [0, 0];
    for entry in std::fs::read_dir(dir).unwrap() {
        let path = entry.unwrap().path();
        let input = std::fs::read(&path).unwrap();
        let replay = std::panic::catch_unwind(|| {
            let options = OptimizeOptions {
                quality: Quality::Smallest,
                time_budget_ms: Some(1000),
                metadata: Default::default(),
                shrink_hdr: true,
                pure_rust_png: false,
                // As the fuzz target chooses it.
                own_png_quantizer: input.len() % 2 == 1,
                pure_rust_webp: false,
                pure_rust_jpeg: false,
            };
            let _ = decode(input.clone());
            let _ = optimize(input.clone(), options.clone());
            for (remove_location, keep_other) in [(false, false), (true, true)] {
                let policy = MetadataPolicy {
                    remove_location,
                    keep_other,
                };
                let _ = optimize_fast(input.clone(), policy, false);
            }
            for format in [ImageFormat::Png, ImageFormat::Jpeg] {
                let _ = convert(input.clone(), format, options.clone());
            }
            // As the fuzz target runs it: a HEIC's quality search (#161).
            search_foreign_from_bytes(&input);
            [ImageFormat::WebP, ImageFormat::Avif]
                .map(|format| convert(input.clone(), format, options.clone()).is_ok())
        });
        let Ok(converted) = replay else {
            panic!("{} panicked", path.display());
        };
        for (n, ok) in encoded.iter_mut().zip(converted) {
            *n += usize::from(ok);
        }
        count += 1;
    }
    assert!(count >= 5, "corpus has only {count} inputs");
    assert!(
        encoded.iter().all(|&n| n >= 3),
        "inputs converted to WebP and AVIF: {encoded:?}"
    );
}

/// Replays the GIF fuzz target's corpus (#131) as the target runs it.
#[test]
fn every_gif_fuzz_corpus_input_returns_without_panicking() {
    let dir = concat!(env!("CARGO_MANIFEST_DIR"), "/fuzz/corpus/gif_input");
    let mut shrunk = 0;
    for entry in std::fs::read_dir(dir).unwrap() {
        let path = entry.unwrap().path();
        let input = std::fs::read(&path).unwrap();
        let replay = std::panic::catch_unwind(|| scrunch_engine_fuzz_gif(&input));
        let Ok(changed) = replay else {
            panic!("{} panicked", path.display());
        };
        shrunk += usize::from(changed);
    }
    assert!(shrunk >= 2, "only {shrunk} GIFs in the corpus shrank");
}

/// What the GIF fuzz target runs: the input behind a GIF signature when it has none, every
/// preset under both metadata settings, and the fast tier. True when a preset shrank the GIF.
fn scrunch_engine_fuzz_gif(data: &[u8]) -> bool {
    let input = &if data.starts_with(b"GIF87a") || data.starts_with(b"GIF89a") {
        data.to_vec()
    } else {
        [b"GIF89a".as_slice(), data].concat()
    };
    let mut changed = false;
    for quality in [Quality::Lossless, Quality::Smallest] {
        for (remove_location, keep_other) in [(true, false), (false, true)] {
            let options = OptimizeOptions {
                quality,
                time_budget_ms: Some(1000),
                metadata: MetadataPolicy {
                    remove_location,
                    keep_other,
                },
                ..OptimizeOptions::default()
            };
            if let Ok(result) = optimize(input.to_vec(), options) {
                changed |= result.report.changed;
            }
        }
    }
    let _ = optimize_fast(input.to_vec(), MetadataPolicy::default(), false);
    changed
}

/// Replays the sound fuzz target's corpus (#139) as the target runs it: the corpus has whole WAV,
/// AIFF and FLAC files with tags and cover art, and the reader must read them.
#[test]
fn every_audio_fuzz_corpus_input_returns_without_panicking() {
    let dir = concat!(env!("CARGO_MANIFEST_DIR"), "/fuzz/corpus/audio_input");
    let mut read = 0;
    for entry in std::fs::read_dir(dir).unwrap() {
        let path = entry.unwrap().path();
        let input = std::fs::read(&path).unwrap();
        let replay = std::panic::catch_unwind(|| {
            scrunch_engine::fuzz_audio(&input);
            scrunch_engine::read_audio(input.clone(), MetadataPolicy::default()).is_ok()
        });
        let Ok(ok) = replay else {
            panic!("{} panicked", path.display());
        };
        read += usize::from(ok);
    }
    assert!(read >= 3, "only {read} sounds in the corpus were read");
}
