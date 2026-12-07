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
