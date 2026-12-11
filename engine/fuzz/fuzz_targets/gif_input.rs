//! Feeds arbitrary bytes behind a GIF signature to the engine's GIF path (#131): the block
//! reader, the gif crate's decoder, the frames played back on the canvas, the lossless rewrites
//! and the lossy palettes. Any panic, abort, hang or out-of-memory is a bug; errors are fine.
#![no_main]

use libfuzzer_sys::fuzz_target;
use scrunch_engine::{MetadataPolicy, OptimizeOptions, Quality, optimize, optimize_fast};

fuzz_target!(|data: &[u8]| {
    // Every input is a GIF to the engine, so no time goes to other formats.
    let input = if data.starts_with(b"GIF87a") || data.starts_with(b"GIF89a") {
        data.to_vec()
    } else {
        [b"GIF89a".as_slice(), data].concat()
    };
    // Lossless runs the rewrites only; Smallest adds the lossy search. Each metadata setting
    // keeps other extensions.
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
            let _ = optimize(input.clone(), options);
        }
    }
    let _ = optimize_fast(input, MetadataPolicy::default(), false);
});
