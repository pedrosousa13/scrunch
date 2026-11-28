//! Feeds arbitrary bytes to every engine entry point that parses untrusted input.
//! Any panic, abort, hang or out-of-memory is a bug; errors are fine.
#![no_main]

use libfuzzer_sys::fuzz_target;
use scrunch_engine::{OptimizeOptions, decode, optimize};

fuzz_target!(|data: &[u8]| {
    let _ = decode(data.to_vec());
    let _ = optimize(data.to_vec(), OptimizeOptions { level: 0, timeout_ms: None });
});
