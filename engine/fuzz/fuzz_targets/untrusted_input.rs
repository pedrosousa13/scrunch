//! Feeds arbitrary bytes to every engine entry point that parses untrusted input.
//! Any panic, abort, hang or out-of-memory is a bug; errors are fine.
#![no_main]

use libfuzzer_sys::fuzz_target;
use scrunch_engine::{
    ImageFormat, MetadataPolicy, OptimizeOptions, Quality, convert, decode, optimize,
    optimize_fast, search_foreign_from_bytes,
};

fuzz_target!(|data: &[u8]| {
    let _ = decode(data.to_vec());
    // Smallest runs every path: validation, lossless, and the lossy search with its decoders.
    // The PNG quantizer follows the input's length, so both run: a byte added after a PNG's
    // end changes nothing else.
    let options = OptimizeOptions {
        quality: Quality::Smallest,
        time_budget_ms: Some(1000),
        metadata: MetadataPolicy::default(),
        shrink_hdr: true,
        pure_rust_png: false,
        own_png_quantizer: data.len() % 2 == 1,
        pure_rust_webp: false,
        pure_rust_jpeg: false,
    };
    let _ = optimize(data.to_vec(), options.clone());
    // The Pure-Rust JPEG setting rewrites a JPEG with zenjpeg, which parses the input itself
    // (#200).
    let pure_rust_jpeg = OptimizeOptions { pure_rust_jpeg: true, ..options.clone() };
    let _ = optimize(data.to_vec(), pure_rust_jpeg);
    // Each metadata setting reads the EXIF differently: rebuilt, or with the GPS data blanked.
    for (remove_location, keep_other) in [(false, false), (true, true)] {
        let _ = optimize_fast(data.to_vec(), MetadataPolicy { remove_location, keep_other }, false);
    }
    // Converting reaches the other formats' encoders (WebP and AVIF too) and the metadata
    // carried across.
    for format in [ImageFormat::Png, ImageFormat::Jpeg, ImageFormat::WebP, ImageFormat::Avif] {
        let _ = convert(data.to_vec(), format, options.clone());
    }
    // A HEIC's quality search (#161): its size, pixels, color profile and encoder outputs come
    // from ImageIO in the helper, so from the file; here from the input.
    search_foreign_from_bytes(data);
});
