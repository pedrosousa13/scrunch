//! Replays the committed fuzz corpus through the engine: every input must return, not panic.
use scrunch_engine::{OptimizeOptions, Quality, decode, optimize};

#[test]
fn every_fuzz_corpus_input_returns_without_panicking() {
    let dir = concat!(env!("CARGO_MANIFEST_DIR"), "/fuzz/corpus/untrusted_input");
    let mut count = 0;
    for entry in std::fs::read_dir(dir).unwrap() {
        let path = entry.unwrap().path();
        let input = std::fs::read(&path).unwrap();
        let replay = std::panic::catch_unwind(|| {
            let _ = decode(input.clone());
            let _ = optimize(
                input,
                OptimizeOptions {
                    quality: Quality::Smallest,
                    time_budget_ms: Some(1000),
                },
            );
        });
        assert!(replay.is_ok(), "{} panicked", path.display());
        count += 1;
    }
    assert!(count >= 5, "corpus has only {count} inputs");
}
