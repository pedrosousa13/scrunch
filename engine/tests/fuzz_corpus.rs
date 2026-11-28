//! Replays the committed fuzz corpus through the engine: every input must return, not panic.
use scrunch_engine::{ImageFormat, OptimizeOptions, Quality, convert, decode, is_opaque, optimize};

#[test]
fn every_fuzz_corpus_input_returns_without_panicking() {
    let dir = concat!(env!("CARGO_MANIFEST_DIR"), "/fuzz/corpus/untrusted_input");
    let mut count = 0;
    for entry in std::fs::read_dir(dir).unwrap() {
        let path = entry.unwrap().path();
        let input = std::fs::read(&path).unwrap();
        let replay = std::panic::catch_unwind(|| {
            let options = OptimizeOptions {
                quality: Quality::Smallest,
                time_budget_ms: Some(1000),
            };
            let _ = decode(input.clone());
            let _ = is_opaque(input.clone());
            let _ = optimize(input.clone(), options.clone());
            for format in [ImageFormat::Png, ImageFormat::Jpeg] {
                let _ = convert(input.clone(), format, options.clone());
            }
        });
        assert!(replay.is_ok(), "{} panicked", path.display());
        count += 1;
    }
    assert!(count >= 5, "corpus has only {count} inputs");
}
