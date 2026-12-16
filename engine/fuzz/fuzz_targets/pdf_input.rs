//! Feeds arbitrary bytes behind a PDF header to the engine's PDF path (#134): Ghostscript's PDF
//! interpreter and its pdfwrite device, run on file descriptors as the helper runs them, and the
//! metadata blanking of the JPEGs in its output. The signature check (#135) runs on each input,
//! read whole and in short reads, which must agree. Any crash, hang or out-of-memory is a bug;
//! errors are fine.
#![no_main]

use std::fs::File;
use std::os::fd::AsRawFd;
use std::os::unix::fs::FileExt;
use std::sync::OnceLock;

use libfuzzer_sys::fuzz_target;
use scrunch_engine::{MetadataPolicy, Quality, fuzz_pdf_signature, shrink_pdf};

/// The input and output files, made once per process and written over for each input.
fn files() -> &'static (File, File) {
    static FILES: OnceLock<(File, File)> = OnceLock::new();
    FILES.get_or_init(|| {
        let dir = std::env::temp_dir();
        let open = |name: &str| {
            let path = dir.join(format!("scrunch-fuzz-{}-{name}.pdf", std::process::id()));
            let file = File::options()
                .read(true)
                .write(true)
                .create(true)
                .truncate(true)
                .open(&path)
                .unwrap();
            std::fs::remove_file(&path).unwrap();
            file
        };
        (open("input"), open("output"))
    })
}

fuzz_target!(|data: &[u8]| {
    let input = if data.starts_with(b"%PDF-") {
        data.to_vec()
    } else {
        [b"%PDF-1.7\n".as_slice(), data].concat()
    };
    let (file, output) = files();
    file.set_len(0).unwrap();
    file.write_all_at(&input, 0).unwrap();
    // One preset and policy per input, chosen by its length, so each input costs one run:
    // Lossless keeps the images, Smallest downsamples and encodes them again.
    let quality = [Quality::Lossless, Quality::Balanced, Quality::Smallest][input.len() % 3];
    let policy = MetadataPolicy {
        remove_location: input.len() % 2 == 0,
        keep_other: input.len() % 4 >= 2,
    };
    let signed = fuzz_pdf_signature(&input);
    // A signed input goes through Ghostscript too, as "Shrink anyway" sends it.
    let _ = shrink_pdf(file.as_raw_fd(), output.as_raw_fd(), quality, policy, signed);
});
