//! Shrinking a PDF with Ghostscript (#134). Ghostscript reads the PDF and writes the result
//! through file descriptors the app opened: it opens no file by path (csrc/ghostscript_shim.c).

use std::ffi::{CString, c_char, c_int};
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::os::fd::{BorrowedFd, RawFd};
use std::os::unix::fs::FileExt;

use crate::{EngineError, MetadataPolicy, Quality, metadata};

unsafe extern "C" {
    fn scrunch_gs_run(
        input: c_int,
        output: c_int,
        argc: c_int,
        argv: *const *const c_char,
        errors: *mut c_char,
        errors_size: usize,
    ) -> c_int;
}

/// What shrinking a PDF gave.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PdfOutcome {
    /// A smaller PDF of `size` bytes was written to the output.
    Shrunk { size: u64 },
    /// Nothing smaller came out: the output is left empty, and the PDF stays as it is.
    Unchanged,
    /// With Remove location on, the PDF has an attachment: nothing is written, and the PDF stays
    /// as it is (`has_attachment`).
    HasAttachment,
}

/// Shrinks the PDF that the file descriptor `input` reads into `output`, a file open for
/// reading and writing, at `quality` and with the metadata `policy` keeps (`ghostscript_args`).
/// The output is written only when it is smaller than the input; otherwise it is left empty and
/// the outcome is [`PdfOutcome::Unchanged`]. Neither descriptor is closed.
///
/// Ghostscript keeps of the document information only the title, author, subject, keywords and
/// creator, and writes XMP of its own from them: a location elsewhere in either goes. With "Keep
/// other metadata" off, those go too (`ghostscript_args`). A JPEG it copies keeps its own
/// metadata, which is blanked where it is as the policy says (`blank_image_metadata`). When a
/// JPEG cannot be read for that, nothing is written.
///
/// Ghostscript keeps a document's attachments as they are, and an attached photo can hold a
/// location. So with Remove location on, a PDF with an attachment is left as it is: nothing is
/// written, and the outcome is [`PdfOutcome::HasAttachment`] (`has_attachment`).
#[uniffi::export]
pub fn shrink_pdf(
    input: i32,
    output: i32,
    quality: Quality,
    policy: MetadataPolicy,
) -> Result<PdfOutcome, EngineError> {
    let invalid = |reason: String| EngineError::InvalidPdf { reason };
    let open = |fd: RawFd| -> Result<File, EngineError> {
        if fd < 0 {
            return Err(invalid("no file".into()));
        }
        // SAFETY: the caller keeps the descriptor open for the call; this duplicates it.
        let borrowed = unsafe { BorrowedFd::borrow_raw(fd) };
        let owned = borrowed.try_clone_to_owned();
        owned.map(File::from).map_err(|e| invalid(e.to_string()))
    };
    let (input_file, mut output_file) = (open(input)?, open(output)?);
    let input_size = input_file
        .metadata()
        .map_err(|e| invalid(e.to_string()))?
        .len();
    output_file.set_len(0).map_err(|e| invalid(e.to_string()))?;
    if policy.remove_location && has_attachment(&input_file).map_err(|e| invalid(e.to_string()))? {
        return Ok(PdfOutcome::HasAttachment);
    }
    run_ghostscript(input, output, &ghostscript_args(quality, policy)).map_err(invalid)?;
    let mut pdf = Vec::new();
    output_file
        .seek(SeekFrom::Start(0))
        .and_then(|_| output_file.read_to_end(&mut pdf))
        .map_err(|e| invalid(format!("cannot read the result: {e}")))?;
    let unchanged = |file: &File| {
        file.set_len(0).map_err(|e| invalid(e.to_string()))?;
        Ok(PdfOutcome::Unchanged)
    };
    if !pdf.starts_with(b"%PDF-") || pdf.len() as u64 >= input_size {
        return unchanged(&output_file);
    }
    if !(policy.keep_other && !policy.remove_location) {
        if let Err(reason) = blank_image_metadata(&mut pdf, policy) {
            output_file.set_len(0).map_err(|e| invalid(e.to_string()))?;
            return Err(invalid(reason));
        }
        output_file
            .write_all_at(&pdf, 0)
            .map_err(|e| invalid(e.to_string()))?;
    }
    Ok(PdfOutcome::Shrunk {
        size: pdf.len() as u64,
    })
}

/// Whether the PDF in `file` has an attachment, which Ghostscript keeps as it is: the name
/// `/EmbeddedFile` (of the document's attachments, `/EmbeddedFiles`, or of an attached file's
/// stream) or `/FileAttachment` (an annotation with a file) is in its bytes, with each `#xx` in
/// them read as the character it stands for, as Ghostscript reads a name. The file is read a
/// megabyte at a time.
fn has_attachment(file: &File) -> std::io::Result<bool> {
    has_attachment_in_reads(file, 1 << 20)
}

/// [`has_attachment`], reading `file` `chunk` bytes at a time.
fn has_attachment_in_reads(file: &File, chunk: usize) -> std::io::Result<bool> {
    const NAMES: [&[u8]; 2] = [b"/EmbeddedFile", b"/FileAttachment"];
    // Enough of the end of each read kept to find a name that two reads cut, with every
    // character after its slash written as `#xx`: three bytes each.
    const KEPT: usize = 3 * b"/FileAttachment".len() - 1;
    let mut buffer = vec![0; chunk];
    let (mut offset, mut kept) = (0, 0);
    loop {
        let read = file.read_at(&mut buffer[kept..], offset)?;
        if read == 0 {
            return Ok(false);
        }
        offset += read as u64;
        let filled = kept + read;
        let bytes = unescape_names(&buffer[..filled]);
        if NAMES
            .iter()
            .any(|name| find_from(&bytes, name, 0).is_some())
        {
            return Ok(true);
        }
        kept = KEPT.min(filled);
        buffer.copy_within(filled - kept..filled, 0);
    }
}

/// `bytes` with each `#` and two hex digits after it read as the byte they stand for, as in a
/// PDF name. Outside names too: that can only find more, so an attachment is never missed.
fn unescape_names(bytes: &[u8]) -> Vec<u8> {
    let hex = |b: u8| (b as char).to_digit(16);
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if let (b'#', Some(&high), Some(&low)) = (bytes[i], bytes.get(i + 1), bytes.get(i + 2))
            && let (Some(high), Some(low)) = (hex(high), hex(low))
        {
            out.push((high * 16 + low) as u8);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    out
}

/// Runs Ghostscript with `args` on the two descriptors; its error output on failure.
fn run_ghostscript(input: RawFd, output: RawFd, args: &[String]) -> Result<(), String> {
    let args: Vec<CString> = args
        .iter()
        .map(|a| CString::new(a.as_str()).expect("no NUL in an argument"))
        .collect();
    let argv: Vec<*const c_char> = args.iter().map(|a| a.as_ptr()).collect();
    let mut errors = vec![0u8; 4096];
    // SAFETY: argv points to `args.len()` NUL-terminated strings that outlive the call, and
    // `errors` is writable for its length.
    let code = unsafe {
        scrunch_gs_run(
            input,
            output,
            argv.len() as c_int,
            argv.as_ptr(),
            errors.as_mut_ptr().cast(),
            errors.len(),
        )
    };
    if code >= 0 {
        return Ok(());
    }
    let printed = String::from_utf8_lossy(
        &errors[..errors.iter().position(|&b| b == 0).unwrap_or(errors.len())],
    )
    .trim()
    .to_string();
    let last: String = printed
        .lines()
        .rev()
        .take(3)
        .collect::<Vec<_>>()
        .join(" / ");
    Err(if last.is_empty() {
        format!("Ghostscript failed ({code})")
    } else {
        format!("Ghostscript failed ({code}): {last}")
    })
}

/// Blanks, where it is, the metadata `policy` removes from every JPEG image in `pdf`, a PDF as
/// pdfwrite writes it ([`metadata::blank_metadata`]): the same bytes count, so every offset in
/// the file still holds. Each JPEG is found by its stream: a dictionary with the DCTDecode
/// filter and a direct length, whose data starts with a JPEG's start of image. An error when a
/// DCTDecode stream does not look so, or when where a stream's dictionary starts is not known
/// for sure ([`dictionary_start`]): then it is not known whether it is a JPEG, and its metadata
/// could not be blanked. That holds for any stream, as its dictionary is what tells.
pub(crate) fn blank_image_metadata(pdf: &mut [u8], policy: MetadataPolicy) -> Result<(), String> {
    let mut at = 0;
    while let Some(found) = find_from(pdf, b"stream", at) {
        at = found + b"stream".len();
        // The keyword ends the dictionary, and its line ends right after it.
        let data = match pdf.get(at..at + 2) {
            Some([b'\r', b'\n']) => at + 2,
            Some([b'\n', _]) => at + 1,
            _ => continue,
        };
        if !pdf[..found].trim_ascii_end().ends_with(b">>") {
            continue;
        }
        let Some(start) = dictionary_start(pdf, found) else {
            return Err("a stream's dictionary in the PDF cannot be read".into());
        };
        let dictionary = &pdf[start..found];
        if !metadata::contains(dictionary, b"/DCTDecode") {
            continue;
        }
        let length = direct_length(dictionary)
            .ok_or_else(|| "a JPEG image in the PDF has no length to read".to_string())?;
        let end = data
            .checked_add(length)
            .filter(|&end| end <= pdf.len())
            .ok_or_else(|| "a JPEG image in the PDF is cut short".to_string())?;
        let jpeg = &mut pdf[data..end];
        if !jpeg.starts_with(&[0xFF, 0xD8]) {
            return Err("a JPEG image in the PDF is not a JPEG".into());
        }
        if let Some(blanked) = metadata::blank_metadata(jpeg, policy) {
            jpeg.copy_from_slice(&blanked.bytes);
        }
        at = end;
    }
    Ok(())
}

/// Where the dictionary of the stream whose `stream` keyword is at `end` starts: right after
/// the nearest object's start (`<number> <number> obj`, first on its line) within 4096 bytes
/// before `end` from which a dictionary reads to `end` ([`dictionary_read`]). None when there is
/// none, or when that dictionary has a comment or a backslash outside its strings: so read, it
/// could be the end of a string in a longer dictionary, with the object's start written in it.
fn dictionary_start(pdf: &[u8], end: usize) -> Option<usize> {
    let window = end.saturating_sub(4096);
    let mut before = end;
    while let Some(obj) = rfind(&pdf[window..before], b"obj").map(|i| window + i) {
        before = obj;
        if !is_object_start(pdf, obj) {
            continue;
        }
        match dictionary_read(pdf, obj + b"obj".len(), end) {
            Some(true) => return Some(obj + b"obj".len()),
            Some(false) => return None,
            None => {}
        }
    }
    None
}

/// Whether the `obj` at `at` in `pdf` is a keyword that starts an object: two numbers before
/// it, first on their line, and whitespace or a dictionary after it.
fn is_object_start(pdf: &[u8], at: usize) -> bool {
    if !matches!(
        pdf.get(at + b"obj".len()),
        None | Some(b'<') | Some(b' ' | b'\t' | b'\n' | b'\r')
    ) {
        return false;
    }
    let mut i = at;
    for _ in 0..2 {
        let spaces = pdf[..i]
            .iter()
            .rev()
            .take_while(|b| is_whitespace(**b))
            .count();
        let digits = pdf[..i - spaces]
            .iter()
            .rev()
            .take_while(|b| b.is_ascii_digit())
            .count();
        if spaces == 0 || digits == 0 {
            return false;
        }
        i -= spaces + digits;
    }
    pdf[..i]
        .iter()
        .rev()
        .take_while(|b| !matches!(b, b'\n' | b'\r'))
        .all(|b| matches!(b, b' ' | b'\t'))
}

/// Whether `b` is whitespace in a PDF.
fn is_whitespace(b: u8) -> bool {
    matches!(b, b' ' | b'\t' | b'\n' | b'\r' | b'\x0C' | b'\0')
}

/// How a dictionary reads from `at` in `pdf`, token by token: None when none starts there or it
/// does not end, with only whitespace after it, at `end`; otherwise whether it has no comment
/// and no backslash outside its strings. A `)` outside a string ends nothing: None.
fn dictionary_read(pdf: &[u8], mut at: usize, end: usize) -> Option<bool> {
    let bytes = &pdf[..end];
    let delimiter = |b: u8| is_whitespace(b) || b"()<>[]{}/%".contains(&b);
    let (mut depth, mut clean) = (0usize, true);
    loop {
        let b = *bytes.get(at)?;
        if is_whitespace(b) {
            at += 1;
        } else if depth == 0 && !bytes[at..].starts_with(b"<<") {
            return None;
        } else if b == b'%' {
            clean = false;
            at += bytes[at..]
                .iter()
                .take_while(|b| !matches!(b, b'\n' | b'\r'))
                .count();
        } else if b == b'(' {
            let mut nesting = 0;
            loop {
                match *bytes.get(at)? {
                    b'\\' => at += 1,
                    b'(' => nesting += 1,
                    b')' => nesting -= 1,
                    _ => {}
                }
                at += 1;
                if nesting == 0 {
                    break;
                }
            }
        } else if bytes[at..].starts_with(b"<<") || b == b'[' {
            depth += 1;
            at += if b == b'[' { 1 } else { 2 };
        } else if bytes[at..].starts_with(b">>") || b == b']' {
            depth = depth.checked_sub(1)?;
            at += if b == b']' { 1 } else { 2 };
            if depth == 0 {
                return (b == b'>' && bytes[at..].iter().all(|&b| is_whitespace(b)))
                    .then_some(clean);
            }
        } else if b == b'<' {
            let length = bytes[at + 1..].iter().position(|&b| b == b'>')?;
            let hex = &bytes[at + 1..at + 1 + length];
            if !hex
                .iter()
                .all(|&b| b.is_ascii_hexdigit() || is_whitespace(b))
            {
                return None;
            }
            at += length + 2;
        } else if matches!(b, b')' | b'>' | b'{' | b'}') {
            return None;
        } else {
            // A name or another token: up to the next delimiter.
            let length = 1 + bytes[at + 1..]
                .iter()
                .take_while(|&&b| !delimiter(b))
                .count();
            clean &= !bytes[at..at + length].contains(&b'\\');
            at += length;
        }
    }
}

/// Where `needle` first is in `bytes` from `from` on.
fn find_from(bytes: &[u8], needle: &[u8], from: usize) -> Option<usize> {
    let rest = bytes.get(from..)?;
    rest.windows(needle.len())
        .position(|w| w == needle)
        .map(|i| from + i)
}

/// Where `needle` last is in `bytes`.
fn rfind(bytes: &[u8], needle: &[u8]) -> Option<usize> {
    bytes.windows(needle.len()).rposition(|w| w == needle)
}

/// The value of a dictionary's `/Length` when it is a number, not a reference.
fn direct_length(dictionary: &[u8]) -> Option<usize> {
    let after = find_from(dictionary, b"/Length", 0)? + b"/Length".len();
    let rest = dictionary[after..].trim_ascii_start();
    let digits = rest.iter().take_while(|b| b.is_ascii_digit()).count();
    let tail = rest[digits..].trim_ascii_start();
    // "12 0 R" is a reference.
    if digits == 0 || tail.first().is_some_and(u8::is_ascii_digit) {
        return None;
    }
    std::str::from_utf8(&rest[..digits]).ok()?.parse().ok()
}

/// The name the shim gives the input file descriptor (csrc/ghostscript_shim.c).
const INPUT_NAME: &str = "scrunch-input.pdf";
/// The name the shim gives the output file descriptor.
const OUTPUT_NAME: &str = "scrunch-output.pdf";

/// How a preset changes a PDF's images: the resolution, in dots per inch, color and gray images
/// are downsampled to and monochrome ones, and the JPEG settings of the images Ghostscript
/// encodes (QFactor: 0.15 is near lossless, 0.76 is Ghostscript's screen setting; the samples
/// are the chroma subsampling, 1 for none). None at Lossless, which changes no image.
struct ImageSettings {
    resolution: u32,
    mono_resolution: u32,
    q_factor: f64,
    samples: &'static str,
}

impl ImageSettings {
    fn of(quality: Quality) -> Option<Self> {
        let score = match quality {
            Quality::Lossless => return None,
            Quality::Balanced => crate::BALANCED_SCORE,
            Quality::Smallest => crate::SMALLEST_SCORE,
            Quality::Target { score } if score.is_nan() || score >= 100.0 => return None,
            Quality::Target { score } => score,
        };
        Some(if score >= crate::BALANCED_SCORE {
            Self {
                resolution: 150,
                mono_resolution: 300,
                q_factor: 0.4,
                samples: "[1 1 1 1]",
            }
        } else {
            Self {
                resolution: 100,
                mono_resolution: 200,
                q_factor: 0.76,
                samples: "[2 1 1 2]",
            }
        })
    }
}

/// The command line Ghostscript runs with for `quality` and `policy` (its first item is the
/// program name). Always `-dSAFER` and the pdfwrite device, which writes text, vectors and
/// fonts as they are: nothing is rasterized. Pages are never turned. An error that Ghostscript
/// would work around stops the run (`-dPDFSTOPONERROR`): a damaged file stays as it is rather
/// than lose what Ghostscript skipped.
///
/// At Lossless no image changes: none is downsampled, a JPEG is copied as it is, and every
/// other image Ghostscript writes again is Flate (lossless). Balanced and Smallest downsample
/// images above 1.5 times the preset's resolution to it, and encode photos as JPEG; a JPEG that
/// is not downsampled is copied as it is, so it never loses quality twice.
///
/// With Remove location on, a JPEG 2000 image is written again rather than copied: its boxes
/// can hold a location, which nothing here reads. A JPEG is still copied; its metadata is
/// blanked afterwards ([`blank_image_metadata`]).
///
/// With "Keep other metadata" off, the document information keys Ghostscript keeps from the
/// input are set to empty strings, after the input (Ghostscript takes them as it opens it, and
/// the last value of a key wins), and no XMP is written (`-dOmitXMP`). The producer is always
/// Ghostscript, and the dates are those of the run. Ghostscript still writes the
/// `%%Invocation:` comment with these arguments: it has no option to leave it out.
pub(crate) fn ghostscript_args(quality: Quality, policy: MetadataPolicy) -> Vec<String> {
    let mut args: Vec<String> = [
        "gs",
        "-dSAFER",
        "-dBATCH",
        "-dNOPAUSE",
        "-dQUIET",
        "-dPDFSTOPONERROR",
        "-sDEVICE=pdfwrite",
        "-dAutoRotatePages=/None",
        "-dDetectDuplicateImages=true",
        "-dCompressFonts=true",
        "-dSubsetFonts=true",
        "-dPassThroughJPEGImages=true",
    ]
    .map(String::from)
    .into();
    args.push(format!(
        "-dPassThroughJPXImages={}",
        !policy.remove_location
    ));
    if !policy.keep_other {
        args.push("-dOmitXMP=true".into());
    }
    let settings = ImageSettings::of(quality);
    let downsample = settings.is_some();
    for kind in ["Color", "Gray", "Mono"] {
        args.push(format!("-dDownsample{kind}Images={downsample}"));
    }
    let mut code = None;
    match settings {
        None => {
            for kind in ["Color", "Gray"] {
                args.push(format!("-dAutoFilter{kind}Images=false"));
                args.push(format!("-d{kind}ImageFilter=/FlateEncode"));
            }
        }
        Some(settings) => {
            for kind in ["Color", "Gray"] {
                args.push(format!("-d{kind}ImageDownsampleType=/Bicubic"));
                args.push(format!("-d{kind}ImageResolution={}", settings.resolution));
            }
            args.push("-dMonoImageDownsampleType=/Subsample".into());
            args.push(format!(
                "-dMonoImageResolution={}",
                settings.mono_resolution
            ));
            let dict = format!(
                "<< /QFactor {} /Blend 1 /HSamples {} /VSamples {} >>",
                settings.q_factor, settings.samples, settings.samples
            );
            code = Some(format!(
                "<< /ColorACSImageDict {dict} /GrayACSImageDict {dict} >> setdistillerparams"
            ));
        }
    }
    args.push(format!("-sOutputFile={OUTPUT_NAME}"));
    if let Some(code) = code {
        args.push("-c".into());
        args.push(code);
    }
    args.push("-f".into());
    args.push(INPUT_NAME.into());
    if !policy.keep_other {
        let blanks: String = DOCINFO_KEYS.map(|key| format!("/{key} () ")).concat();
        args.push("-c".into());
        args.push(format!("[ {blanks}/DOCINFO pdfmark"));
    }
    args
}

/// The document information keys Ghostscript keeps from the input PDF (pdf/pdf_mark.c,
/// `pdfi_pdfmark_write_docinfo`).
const DOCINFO_KEYS: [&str; 5] = ["Title", "Author", "Subject", "Keywords", "Creator"];

#[cfg(test)]
mod tests {
    use super::*;

    const PRESETS: [Quality; 3] = [Quality::Lossless, Quality::Balanced, Quality::Smallest];

    fn policies() -> [MetadataPolicy; 3] {
        [
            MetadataPolicy::default(),
            MetadataPolicy {
                remove_location: false,
                keep_other: true,
            },
            MetadataPolicy {
                remove_location: true,
                keep_other: true,
            },
        ]
    }

    fn has(args: &[String], arg: &str) -> bool {
        args.iter().any(|a| a == arg)
    }

    /// The value of `-d<name>=` or `-s<name>=` in `args`, when it is there once.
    fn value<'a>(args: &'a [String], name: &str) -> Option<&'a str> {
        let mut values = args.iter().filter_map(|a| {
            a.strip_prefix("-d")
                .or_else(|| a.strip_prefix("-s"))
                .and_then(|a| a.strip_prefix(name))
                .and_then(|a| a.strip_prefix('='))
        });
        let first = values.next();
        assert!(values.next().is_none(), "{name} is set twice in {args:?}");
        first
    }

    #[test]
    fn every_preset_runs_safer_with_pdfwrite_and_nothing_that_rasterizes() {
        for quality in PRESETS {
            for policy in policies() {
                let args = ghostscript_args(quality, policy);
                assert!(has(&args, "-dSAFER"), "{quality:?}: {args:?}");
                assert_eq!(value(&args, "DEVICE"), Some("pdfwrite"), "{args:?}");
                // Text drawn as paths or as pixels, a resolution for a raster, or SAFER off.
                for banned in [
                    "NoOutputFonts",
                    "NOSAFER",
                    "DELAYSAFER",
                    "FILTERTEXT",
                    "FILTERVECTOR",
                ] {
                    assert!(
                        !args.iter().any(|a| a.contains(banned)),
                        "{banned} in {args:?}"
                    );
                }
                assert!(!args.iter().any(|a| a.starts_with("-r")), "{args:?}");
                // Never turns pages around: a scan stays as the user saw it.
                assert_eq!(value(&args, "AutoRotatePages"), Some("/None"));
            }
        }
    }

    /// The PostScript code after the input, where the arguments have one.
    fn code_after_input(args: &[String]) -> Option<&str> {
        let input = args.iter().position(|a| a == INPUT_NAME)?;
        let rest = &args[input + 1..];
        assert!(rest.len() <= 2, "{args:?}");
        (rest.first()? == "-c").then(|| rest[1].as_str())
    }

    #[test]
    fn with_keep_other_off_the_document_information_and_xmp_go() {
        for quality in PRESETS {
            for remove_location in [true, false] {
                let policy = MetadataPolicy {
                    remove_location,
                    keep_other: false,
                };
                let args = ghostscript_args(quality, policy);
                assert_eq!(value(&args, "OmitXMP"), Some("true"), "{args:?}");
                // After the input: Ghostscript takes the input's document information as it
                // opens it, and the last value it gets for a key is the one it writes.
                let code = code_after_input(&args).expect("code after the input");
                assert_eq!(
                    code,
                    "[ /Title () /Author () /Subject () /Keywords () /Creator () /DOCINFO pdfmark"
                );
            }
        }
    }

    #[test]
    fn with_keep_other_on_the_document_information_and_xmp_stay() {
        for quality in PRESETS {
            for remove_location in [true, false] {
                let policy = MetadataPolicy {
                    remove_location,
                    keep_other: true,
                };
                let args = ghostscript_args(quality, policy);
                assert_eq!(value(&args, "OmitXMP"), None, "{args:?}");
                assert_eq!(code_after_input(&args), None, "{args:?}");
                assert!(!args.iter().any(|a| a.contains("DOCINFO")), "{args:?}");
            }
        }
    }

    /// A JPEG stream whose dictionary starts more than 4096 bytes before its data: its metadata
    /// cannot be blanked, so nothing is written rather than the JPEG keep its location.
    #[test]
    fn a_jpeg_whose_dictionary_is_too_long_to_read_is_an_error() {
        let mut pdf = b"%PDF-1.7\n1 0 obj\n<< /Filter /DCTDecode /Length 4 /Junk (".to_vec();
        pdf.extend(std::iter::repeat_n(b'x', 5000));
        pdf.extend(b") >>\nstream\n\xFF\xD8\xFF\xD9\nendstream\nendobj\n");
        assert!(blank_image_metadata(&mut pdf, MetadataPolicy::default()).is_err());
    }

    /// A long JPEG stream's dictionary, with `tail` at its end, more than 4096 bytes after the
    /// `/DCTDecode` at its start.
    fn long_jpeg_dictionary(tail: &[u8]) -> Vec<u8> {
        let mut pdf = b"%PDF-1.7\n1 0 obj\n<< /Filter /DCTDecode /Length 4 /Junk (".to_vec();
        pdf.extend(std::iter::repeat_n(b'x', 5000));
        pdf.extend(tail);
        pdf.extend(b" >>\nstream\n\xFF\xD8\xFF\xD9\nendstream\nendobj\n");
        pdf
    }

    /// An "obj" in the last 4096 bytes of a long JPEG dictionary that does not start an object:
    /// in a name, in a string, or an object's start written in a string. Where the dictionary
    /// starts is not known, so neither is whether it is a JPEG: an error.
    #[test]
    fn an_obj_that_does_not_start_the_dictionary_is_not_taken_for_its_start() {
        for tail in [
            &b") /Subobj 1"[..],
            b" an obj here)",
            b"\n2 0 obj\n<< /T\\(x)",
        ] {
            let mut pdf = long_jpeg_dictionary(tail);
            let blanked = blank_image_metadata(&mut pdf, MetadataPolicy::default());
            assert!(blanked.is_err(), "{}", String::from_utf8_lossy(tail));
        }
    }

    /// A short dictionary with an object's start written in a string is still read from the
    /// object's real start: a JPEG stream is one, another stream is not.
    #[test]
    fn a_dictionary_with_an_obj_in_a_string_is_read_from_its_start() {
        let stream = |filter: &str, data: &[u8]| {
            let mut pdf = format!(
                "%PDF-1.7\n1 0 obj\n<< {filter} /Length 2 /S (2 0 obj << /A 1 >>) >>\nstream\n"
            )
            .into_bytes();
            pdf.extend(data);
            pdf.extend(b"\nendstream\nendobj\n");
            pdf
        };
        let policy = MetadataPolicy::default();
        let not_jpeg = blank_image_metadata(&mut stream("/Filter /DCTDecode", b"ab"), policy);
        assert_eq!(
            not_jpeg,
            Err("a JPEG image in the PDF is not a JPEG".into())
        );
        let flate = blank_image_metadata(&mut stream("/Filter /FlateDecode", b"ab"), policy);
        assert_eq!(flate, Ok(()));
    }

    /// A PDF of one page with an uncompressed gray image, which pdfwrite always makes smaller,
    /// with `attachment` attached to the document when there is one. Offsets are worked out, so
    /// Ghostscript reads it with no repair.
    fn pdf_with(attachment: Option<&[u8]>) -> Vec<u8> {
        let pixels = vec![128u8; 200 * 200];
        let mut objects: Vec<Vec<u8>> = Vec::new();
        let names = if attachment.is_some() {
            " /Names << /EmbeddedFiles << /Names [(photo.jpg) 5 0 R] >> >>"
        } else {
            ""
        };
        objects.push(format!("<< /Type /Catalog /Pages 2 0 R{names} >>").into_bytes());
        objects.push(b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>".to_vec());
        objects.push(
            b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Contents 4 0 R \
              /Resources << /XObject << /Im0 7 0 R >> >> >>"
                .to_vec(),
        );
        let content = b"q 200 0 0 200 0 0 cm /Im0 Do Q";
        let mut stream = format!("<< /Length {} >>\nstream\n", content.len()).into_bytes();
        stream.extend(content);
        stream.extend(b"\nendstream");
        objects.push(stream);
        let file = attachment.unwrap_or(b"");
        objects.push(
            b"<< /Type /Filespec /F (photo.jpg) /UF (photo.jpg) /EF << /F 6 0 R >> >>".to_vec(),
        );
        let mut embedded =
            format!("<< /Type /EmbeddedFile /Length {} >>\nstream\n", file.len()).into_bytes();
        embedded.extend(file);
        embedded.extend(b"\nendstream");
        objects.push(embedded);
        let mut image = format!(
            "<< /Type /XObject /Subtype /Image /Width 200 /Height 200 /ColorSpace /DeviceGray \
             /BitsPerComponent 8 /Length {} >>\nstream\n",
            pixels.len()
        )
        .into_bytes();
        image.extend(&pixels);
        image.extend(b"\nendstream");
        objects.push(image);
        if attachment.is_none() {
            // The file spec and its stream stay out: nothing refers to them.
            objects[4] = b"null".to_vec();
            objects[5] = b"null".to_vec();
        }
        let mut pdf = b"%PDF-1.7\n".to_vec();
        let mut offsets = Vec::new();
        for (index, object) in objects.iter().enumerate() {
            offsets.push(pdf.len());
            pdf.extend(format!("{} 0 obj\n", index + 1).bytes());
            pdf.extend(object);
            pdf.extend(b"\nendobj\n");
        }
        let xref = pdf.len();
        pdf.extend(format!("xref\n0 {}\n0000000000 65535 f \n", objects.len() + 1).bytes());
        for offset in offsets {
            pdf.extend(format!("{offset:010} 00000 n \n").bytes());
        }
        pdf.extend(
            format!(
                "trailer\n<< /Size {} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n",
                objects.len() + 1
            )
            .bytes(),
        );
        pdf
    }

    /// Runs [`shrink_pdf`] on `pdf` through files in a new folder: the outcome and the output.
    fn shrink(pdf: &[u8], policy: MetadataPolicy) -> (Result<PdfOutcome, EngineError>, Vec<u8>) {
        use std::os::fd::AsRawFd;
        let folder = std::env::temp_dir().join(format!(
            "scrunch-pdf-test-{}-{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        std::fs::create_dir_all(&folder).unwrap();
        std::fs::write(folder.join("in.pdf"), pdf).unwrap();
        let input = File::open(folder.join("in.pdf")).unwrap();
        let output = File::options()
            .read(true)
            .write(true)
            .create(true)
            .truncate(true)
            .open(folder.join("out.pdf"))
            .unwrap();
        let outcome = shrink_pdf(
            input.as_raw_fd(),
            output.as_raw_fd(),
            Quality::Lossless,
            policy,
        );
        let written = std::fs::read(folder.join("out.pdf")).unwrap();
        std::fs::remove_dir_all(&folder).unwrap();
        (outcome, written)
    }

    /// Ghostscript keeps a document's attachments as they are, and a photo attached could hold
    /// a location. With Remove location on, a PDF with one stays as it is: nothing is written.
    /// With it off, the same PDF shrinks.
    #[test]
    fn with_remove_location_on_a_pdf_with_an_attachment_stays_as_it_is() {
        let photo = b"\xFF\xD8\xFF\xE1 a photo with a GPS location \xFF\xD9";
        let pdf = pdf_with(Some(photo));
        let (outcome, written) = shrink(&pdf, MetadataPolicy::default());
        assert_eq!(outcome.unwrap(), PdfOutcome::HasAttachment);
        assert!(written.is_empty());

        let (outcome, written) = shrink(
            &pdf,
            MetadataPolicy {
                remove_location: false,
                keep_other: false,
            },
        );
        assert_eq!(
            outcome.unwrap(),
            PdfOutcome::Shrunk {
                size: written.len() as u64
            }
        );
        // Ghostscript kept the attachment.
        assert!(find_from(&written, b"/EmbeddedFile", 0).is_some());
    }

    /// Whether `bytes`, in a file, have an attachment, read `chunk` bytes at a time.
    fn attachment_in(bytes: &[u8], chunk: usize) -> bool {
        let folder = std::env::temp_dir().join(format!(
            "scrunch-attachment-test-{}-{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        std::fs::create_dir_all(&folder).unwrap();
        std::fs::write(folder.join("in.pdf"), bytes).unwrap();
        let found = has_attachment_in_reads(&File::open(folder.join("in.pdf")).unwrap(), chunk);
        std::fs::remove_dir_all(&folder).unwrap();
        found.unwrap()
    }

    /// `name` with every character after its slash written as `#xx`, as a PDF may write it.
    fn escaped(name: &str) -> String {
        let rest: String = name[1..].bytes().map(|b| format!("#{b:02x}")).collect();
        format!("/{rest}")
    }

    /// Ghostscript reads `#xx` in a name as the character: an attachment's name written so is
    /// still an attachment.
    #[test]
    fn an_attachment_name_written_with_escapes_is_found() {
        for name in [
            "/EmbeddedFil#65",
            "/FileAttachmen#74",
            "/#45mbeddedFiles",
            "/File#41ttachment",
            &escaped("/EmbeddedFile"),
            &escaped("/FileAttachment"),
        ] {
            let pdf = format!("%PDF-1.7\n1 0 obj\n<< /Type {name} >>\nendobj\n");
            assert!(attachment_in(pdf.as_bytes(), 1 << 20), "{name}");
        }
        let pdf = b"%PDF-1.7\n1 0 obj\n<< /Type /EmbeddedFonts /F#41 1 >>\nendobj\n";
        assert!(!attachment_in(pdf, 1 << 20));
    }

    /// An escaped name, three times as long, is still found where two reads cut it, wherever
    /// the cut is.
    #[test]
    fn an_escaped_attachment_name_that_two_reads_cut_is_found() {
        for name in [escaped("/FileAttachment"), escaped("/EmbeddedFile")] {
            for at in 0..130 {
                let mut pdf = vec![b' '; at];
                pdf.extend(name.as_bytes());
                pdf.extend(b" >>\n");
                assert!(attachment_in(&pdf, 64), "{name} at {at}");
            }
        }
    }

    /// The same PDF without the attachment shrinks with Remove location on.
    #[test]
    fn with_remove_location_on_a_pdf_without_an_attachment_shrinks() {
        let (outcome, written) = shrink(&pdf_with(None), MetadataPolicy::default());
        assert_eq!(
            outcome.unwrap(),
            PdfOutcome::Shrunk {
                size: written.len() as u64
            }
        );
    }

    #[test]
    fn lossless_keeps_every_image_as_it_is() {
        let args = ghostscript_args(Quality::Lossless, MetadataPolicy::default());
        for kind in ["Color", "Gray", "Mono"] {
            assert_eq!(
                value(&args, &format!("Downsample{kind}Images")),
                Some("false")
            );
        }
        for kind in ["Color", "Gray"] {
            assert_eq!(
                value(&args, &format!("AutoFilter{kind}Images")),
                Some("false")
            );
            assert_eq!(
                value(&args, &format!("{kind}ImageFilter")),
                Some("/FlateEncode")
            );
        }
        assert_eq!(value(&args, "PassThroughJPEGImages"), Some("true"));
    }

    #[test]
    fn balanced_and_smallest_downsample_and_recompress_images() {
        let resolution = |quality, kind: &str| -> u32 {
            let args = ghostscript_args(quality, MetadataPolicy::default());
            assert_eq!(
                value(&args, &format!("Downsample{kind}Images")),
                Some("true")
            );
            value(&args, &format!("{kind}ImageResolution"))
                .unwrap()
                .parse()
                .unwrap()
        };
        for kind in ["Color", "Gray"] {
            assert_eq!(resolution(Quality::Balanced, kind), 150);
            assert!(resolution(Quality::Smallest, kind) < 150);
        }
        assert_eq!(resolution(Quality::Balanced, "Mono"), 300);
        assert!(resolution(Quality::Smallest, "Mono") < 300);
        for quality in [Quality::Balanced, Quality::Smallest] {
            let args = ghostscript_args(quality, MetadataPolicy::default());
            // JPEG quality for the images it encodes, through the distiller parameters.
            let code = args
                .iter()
                .find(|a| a.contains("setdistillerparams"))
                .unwrap();
            assert!(
                code.contains("/ColorACSImageDict") && code.contains("/QFactor"),
                "{code}"
            );
        }
    }
}
