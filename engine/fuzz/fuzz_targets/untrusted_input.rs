//! Feeds arbitrary bytes to every engine entry point that parses untrusted input.
//! Any panic, abort, hang or out-of-memory is a bug; errors are fine.
#![no_main]

use libfuzzer_sys::fuzz_target;
use scrunch_engine::{OptimizeOptions, Quality, decode, optimize};

fuzz_target!(|data: &[u8]| {
    let _ = decode(data.to_vec());
    // Smallest runs every path: validation, lossless, and the lossy search with its decoders.
    let options = OptimizeOptions { quality: Quality::Smallest, time_budget_ms: Some(1000) };
    let _ = optimize(data.to_vec(), options);
});
