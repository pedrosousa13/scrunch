//! Feeds arbitrary bytes behind a WAV, AIFF or FLAC signature to the engine's sound reader (#139),
//! which checks the chunks or metadata blocks and reads the tags and cover art before the
//! helper's AVFoundation sees the file, under both metadata settings. The same bytes, read as
//! float samples, go to the MP3 encoder at both presets. Any panic, abort, hang or out-of-memory
//! is a bug; errors are fine.
#![no_main]

use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| scrunch_engine::fuzz_audio(data));
