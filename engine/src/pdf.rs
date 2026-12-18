//! Shrinking a PDF with Ghostscript (#134). Ghostscript reads the PDF and writes the result
//! through file descriptors the app opened: it opens no file by path (csrc/ghostscript_shim.c).

use std::ffi::{CString, c_char, c_int};
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::os::fd::{BorrowedFd, RawFd};
use std::os::unix::fs::FileExt;
use std::sync::Arc;

use crate::{Cancellation, EngineError, FitOutcome, MetadataPolicy, Preset, Quality, metadata};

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
    /// The PDF is digitally signed, and shrinking it was not asked for anyway (#135): nothing is
    /// written, and the PDF stays as it is (`is_signed`). A shrink would make the signature
    /// invalid.
    Signed,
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
///
/// A shrink makes a digital signature invalid. So a signed PDF is left as it is, and the outcome
/// is [`PdfOutcome::Signed`] (`is_signed`), unless `shrink_signed` asks to shrink it anyway
/// (#135). That check comes first: a signed PDF with an attachment is Signed.
#[uniffi::export]
pub fn shrink_pdf(
    input: i32,
    output: i32,
    quality: Quality,
    policy: MetadataPolicy,
    shrink_signed: bool,
) -> Result<PdfOutcome, EngineError> {
    let (input_file, mut output_file) = open_pair(input, output)?;
    if let Some(stays) = stays_as_it_is(&input_file, policy, shrink_signed)? {
        return Ok(stays);
    }
    let args = ghostscript_args(quality, policy);
    let size = input_size(&input_file)?;
    Ok(
        match write_step(input, output, &mut output_file, size, &args, policy)? {
            Some(size) => PdfOutcome::Shrunk { size },
            None => PdfOutcome::Unchanged,
        },
    )
}

/// The error for a PDF that cannot be read or written, for `reason`.
fn invalid(reason: impl ToString) -> EngineError {
    EngineError::InvalidPdf {
        reason: reason.to_string(),
    }
}

/// The input and output descriptors, duplicated, as files; the output emptied.
fn open_pair(input: RawFd, output: RawFd) -> Result<(File, File), EngineError> {
    let open = |fd: RawFd| -> Result<File, EngineError> {
        if fd < 0 {
            return Err(invalid("no file"));
        }
        // SAFETY: the caller keeps the descriptor open for the call; this duplicates it.
        let borrowed = unsafe { BorrowedFd::borrow_raw(fd) };
        let owned = borrowed.try_clone_to_owned();
        owned.map(File::from).map_err(invalid)
    };
    let (input_file, output_file) = (open(input)?, open(output)?);
    output_file.set_len(0).map_err(invalid)?;
    Ok((input_file, output_file))
}

/// The size of the input, in bytes.
fn input_size(input: &File) -> Result<u64, EngineError> {
    Ok(input.metadata().map_err(invalid)?.len())
}

/// Why the PDF in `input` is left as it is, when it is: it is signed and `shrink_signed` is
/// off (#135), or Remove location is on and it has an attachment. The signature comes first.
fn stays_as_it_is(
    input: &File,
    policy: MetadataPolicy,
    shrink_signed: bool,
) -> Result<Option<PdfOutcome>, EngineError> {
    if !shrink_signed && is_signed(input).map_err(invalid)? {
        return Ok(Some(PdfOutcome::Signed));
    }
    if policy.remove_location && has_attachment(input).map_err(invalid)? {
        return Ok(Some(PdfOutcome::HasAttachment));
    }
    Ok(None)
}

/// Runs Ghostscript with `args` from `input` into `output`, whose file is `output_file`, and
/// keeps what it wrote only when it is a PDF smaller than `input_size` bytes, with the metadata
/// `policy` removes blanked: its size. Otherwise, and on an error, the output is left empty.
fn write_step(
    input: RawFd,
    output: RawFd,
    output_file: &mut File,
    input_size: u64,
    args: &[String],
    policy: MetadataPolicy,
) -> Result<Option<u64>, EngineError> {
    let empty = |file: &File| file.set_len(0).map_err(invalid);
    empty(output_file)?;
    let written = (|| {
        run_ghostscript(input, output, args).map_err(invalid)?;
        let mut pdf = Vec::new();
        output_file
            .seek(SeekFrom::Start(0))
            .and_then(|_| output_file.read_to_end(&mut pdf))
            .map_err(|e| invalid(format!("cannot read the result: {e}")))?;
        if !pdf.starts_with(b"%PDF-") || pdf.len() as u64 >= input_size {
            return Ok(None);
        }
        if !(policy.keep_other && !policy.remove_location) {
            blank_image_metadata(&mut pdf, policy).map_err(invalid)?;
            output_file.write_all_at(&pdf, 0).map_err(invalid)?;
        }
        Ok(Some(pdf.len() as u64))
    })();
    if !matches!(written, Ok(Some(_))) {
        empty(output_file)?;
    }
    written
}

/// What Fit under gave for a PDF (#136): how it ended, and the size of the PDF it wrote, None
/// when it wrote none.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct PdfFit {
    pub outcome: FitOutcome,
    pub size: Option<u64>,
}

/// Fit under (#136): shrinks the PDF that `input` reads into `output`, a file open for reading
/// and writing, to at most `max_bytes` bytes, down a ladder of steps: first the shrink
/// [`shrink_pdf`] makes at `quality`, then lower image quality, then lower image resolution, 300
/// down to 72 dpi. The first step whose PDF is smaller than the input and at most `max_bytes` is
/// written, with the metadata `policy` keeps: [`FitOutcome::Fitted`], `downscaled` when it took
/// a lower resolution than the preset's. Text and vectors are never rasterized: only images
/// change.
///
/// When no step fits, nothing is written: [`FitOutcome::UnderLimit`] when the input is already
/// at or under `max_bytes`, [`FitOutcome::DoesNotFit`] otherwise. A PDF that [`shrink_pdf`]
/// leaves as it is, signed (unless `shrink_signed`) or with an attachment under Remove
/// location, does not fit either. `cancellation` stops it between steps, as
/// [`FitOutcome::Cancelled`] with nothing written: a step that runs goes on to its end.
/// Neither descriptor is closed.
#[uniffi::export]
pub fn fit_pdf(
    input: i32,
    output: i32,
    max_bytes: u64,
    quality: Quality,
    policy: MetadataPolicy,
    shrink_signed: bool,
    cancellation: Arc<Cancellation>,
) -> Result<PdfFit, EngineError> {
    let steps = fit_ladder(quality);
    fit_with(
        input,
        output,
        max_bytes,
        &steps,
        policy,
        shrink_signed,
        &cancellation,
        |_| {},
    )
}

/// The number of steps of Fit under's ladder at `quality` (#136): Ghostscript runs once for
/// each when none fits. The app's hang guard for [`fit_pdf`] grows with it.
#[uniffi::export]
pub fn pdf_fit_steps(quality: Quality) -> u32 {
    fit_ladder(quality).len() as u32
}

/// [`fit_pdf`] down `steps`, calling `after_step` with each step's index once it ran.
#[allow(clippy::too_many_arguments)]
fn fit_with(
    input: RawFd,
    output: RawFd,
    max_bytes: u64,
    steps: &[FitStep],
    policy: MetadataPolicy,
    shrink_signed: bool,
    cancellation: &Cancellation,
    mut after_step: impl FnMut(usize),
) -> Result<PdfFit, EngineError> {
    let ended = |outcome| PdfFit {
        outcome,
        size: None,
    };
    let (input_file, mut output_file) = open_pair(input, output)?;
    if stays_as_it_is(&input_file, policy, shrink_signed)?.is_some() {
        return Ok(ended(FitOutcome::DoesNotFit));
    }
    let input_size = input_size(&input_file)?;
    for (index, step) in steps.iter().enumerate() {
        if cancellation.is_cancelled() {
            break;
        }
        let args = step_args(step.images, policy);
        let size = write_step(input, output, &mut output_file, input_size, &args, policy)?;
        after_step(index);
        if cancellation.is_cancelled() {
            break;
        }
        if let Some(size) = size.filter(|&size| size <= max_bytes) {
            let downscaled = step.downscaled;
            return Ok(PdfFit {
                outcome: FitOutcome::Fitted { downscaled },
                size: Some(size),
            });
        }
    }
    output_file.set_len(0).map_err(invalid)?;
    Ok(ended(if cancellation.is_cancelled() {
        FitOutcome::Cancelled
    } else if input_size <= max_bytes {
        FitOutcome::UnderLimit
    } else {
        FitOutcome::DoesNotFit
    }))
}

/// Whether the PDF in `file` has an attachment, which Ghostscript keeps as it is: the name
/// `/EmbeddedFile` (of the document's attachments, `/EmbeddedFiles`, or of an attached file's
/// stream) or `/FileAttachment` (an annotation with a file) is in its bytes, with each `#xx` in
/// them read as the character it stands for, as Ghostscript reads a name. The names are looked
/// for in the inflated data of its object streams too ([`ObjectStreams`], #298), where
/// Ghostscript reads objects as well; an object stream the check cannot read counts as an
/// attachment. The file is read a megabyte at a time.
fn has_attachment(file: &File) -> std::io::Result<bool> {
    has_attachment_in_reads(file, 1 << 20)
}

/// [`has_attachment`], reading `file` `chunk` bytes at a time.
fn has_attachment_in_reads(file: &File, chunk: usize) -> std::io::Result<bool> {
    let mut names = AttachmentNames::default();
    let mut streams = ObjectStreams::default();
    Ok(read_until(file, chunk, |read| names.feed(read) || streams.feed(read))? || streams.finish())
}

/// Finds an attachment's name, `/EmbeddedFile` or `/FileAttachment`, in bytes read in parts of
/// any size, each `#xx` in them read as the character it stands for ([`has_attachment`]).
#[derive(Default)]
struct AttachmentNames {
    /// The end of the bytes read so far.
    kept: Vec<u8>,
}

impl AttachmentNames {
    /// Reads the next bytes: whether a name is in them, or in the bytes kept and them.
    fn feed(&mut self, read: &[u8]) -> bool {
        const NAMES: [&[u8]; 2] = [b"/EmbeddedFile", b"/FileAttachment"];
        // Enough of the end of each read kept to find a name that two reads cut, with every
        // character after its slash written as `#xx`: three bytes each.
        const KEPT: usize = 3 * b"/FileAttachment".len() - 1;
        let bytes = &mut self.kept;
        bytes.extend_from_slice(read);
        let unescaped = unescape_names(bytes);
        bytes.drain(..bytes.len() - KEPT.min(bytes.len()));
        NAMES
            .iter()
            .any(|name| find_from(&unescaped, name, 0).is_some())
    }
}

/// The most bytes [`ObjectStreams`] inflates from one object stream: 32 MiB. A writer puts at
/// most a few hundred small objects in each, some hundred kilobytes inflated, so this is far
/// above a real one. It, and the cap for the file, bound the time a zlib bomb costs.
const OBJECT_STREAM_MAX: u64 = 32 << 20;
/// The most bytes [`ObjectStreams`] inflates from all of a file's object streams: 128 MiB, far
/// above the objects of even a long document. Memory does not grow with either cap: the data
/// inflates through a fixed buffer of [`INFLATE_BUFFER`] bytes.
const OBJECT_STREAMS_MAX: u64 = 128 << 20;
/// The bytes [`ObjectStreams`] inflates at a time, and the most compressed bytes it holds.
const INFLATE_BUFFER: usize = 32 << 10;

/// A PDF's object streams found in its bytes, read in parts of any size, and their data
/// inflated to look for an attachment's name in it ([`AttachmentNames`]), as Ghostscript reads
/// the objects in them. An object stream is a stream whose dictionary has `/Type /ObjStm`, as
/// Ghostscript requires; its object's tokens ([`Lexer`]) are read from its `obj` keyword. A
/// stream whose `/Type` is not a name, as a reference that Ghostscript follows, is read as one
/// too. One counts as an attachment unless it can be checked: its only filter is
/// `/FlateDecode`, with no `/DecodeParms` and no external file (`/F`), and its data inflates as
/// zlib, from the end of line after `stream`, where Ghostscript starts it, to the end of the
/// zlib data, within [`OBJECT_STREAM_MAX`] and [`OBJECT_STREAMS_MAX`]. A name `/ObjStm` in the
/// raw bytes that the tokens do not read, as in a string or a stream's data, counts as an
/// attachment too, and so does a `/Type` there whose value is not a name: Ghostscript finds
/// objects by their offsets and reads a stream's `/Length` bytes, and could read a dictionary
/// there.
#[derive(Default)]
struct ObjectStreams {
    lexer: Lexer,
    check: ObjectStreamCheck,
    raw: RawObjectStreamNames,
}

impl ObjectStreams {
    /// Reads the next bytes: whether an attachment was found so far.
    fn feed(&mut self, bytes: &[u8]) -> bool {
        self.raw.feed(bytes);
        for &b in bytes {
            if self.check.found {
                break;
            }
            self.lexer.step(b, &mut |token| self.check.token(token));
        }
        self.check.found
    }

    /// The end of the file: whether an attachment was found. A stream it cuts ends there.
    fn finish(&mut self) -> bool {
        self.feed(b" ");
        self.check.stream_ends();
        self.check.found
            || self.raw.count > self.check.names
            || self.raw.other_types > self.check.other_types
    }
}

/// What [`ObjectStreams`] read in the tokens.
#[derive(Default)]
struct ObjectStreamCheck {
    /// What the tokens of the object read so far say about its stream.
    object: StreamDictionary,
    /// The object stream whose data is being read.
    stream: Option<ObjectStream>,
    /// The bytes inflated, from all object streams.
    inflated: u64,
    /// The names `/ObjStm` read as tokens.
    names: usize,
    /// The values of `/Type` read as tokens that are not names.
    other_types: usize,
    /// The buffer data inflates into.
    out: Vec<u8>,
    found: bool,
}

/// What the tokens of an object say about its stream, read from its `obj` keyword.
#[derive(Default)]
struct StreamDictionary {
    /// It has the name `/ObjStm`.
    object_stream: bool,
    /// The last token was `/Type`.
    after_type: bool,
    /// A `/Type` in it has a value that is not a name, as a reference, which Ghostscript
    /// follows: it may be `/ObjStm`.
    other_type: bool,
    /// How many `/Filter` names it has.
    filters: usize,
    /// How many of them have `/FlateDecode` after them.
    flate: usize,
    /// The last token was `/Filter`.
    after_filter: bool,
    /// It has `/DecodeParms`, `/F`, `/FFilter` or `/FDecodeParms`, or `/DP`.
    other: bool,
}

/// An object stream whose data is being read.
struct ObjectStream {
    at: DataStart,
    state: Box<miniz_oxide::inflate::stream::InflateState>,
    /// Data read and not inflated yet.
    input: Vec<u8>,
    /// The bytes inflated from it.
    inflated: u64,
    /// Its zlib data ended.
    ended: bool,
    names: AttachmentNames,
}

/// Where in its stream an [`ObjectStream`]'s byte is.
#[derive(PartialEq)]
enum DataStart {
    /// In the line of the `stream` keyword, before its end.
    Line,
    /// After a carriage return that ends that line: a line feed after it is part of the end.
    CarriageReturn,
    /// In the data.
    Data,
}

impl ObjectStreamCheck {
    fn token(&mut self, token: Token) {
        let after_filter = std::mem::take(&mut self.object.after_filter);
        let after_type = std::mem::take(&mut self.object.after_type);
        let object = &mut self.object;
        if after_type && !matches!(token, Token::Name(_)) {
            object.other_type = true;
            self.other_types += 1;
        }
        match token {
            Token::Name(name) => {
                object.flate += usize::from(after_filter && name == b"FlateDecode");
                match name {
                    b"ObjStm" => {
                        object.object_stream = true;
                        self.names += 1;
                    }
                    b"Filter" => {
                        object.filters += 1;
                        object.after_filter = true;
                    }
                    b"Type" => object.after_type = true,
                    b"DecodeParms" | b"DP" | b"F" | b"FFilter" | b"FDecodeParms" => {
                        object.other = true;
                    }
                    _ => {}
                }
            }
            Token::Keyword(b"obj" | b"endobj") => *object = StreamDictionary::default(),
            Token::Keyword(b"stream") => self.stream_starts(),
            Token::Data(b) => self.data(b),
            Token::EndStream => self.stream_ends(),
            _ => {}
        }
    }

    /// A stream's data starts: an object stream's is inflated, when it can be checked.
    fn stream_starts(&mut self) {
        let object = std::mem::take(&mut self.object);
        if !object.object_stream && !object.other_type {
            return;
        }
        if object.filters != 1 || object.flate != 1 || object.other {
            self.found = true;
            return;
        }
        self.stream = Some(ObjectStream {
            at: DataStart::Line,
            state: miniz_oxide::inflate::stream::InflateState::new_boxed(
                miniz_oxide::DataFormat::Zlib,
            ),
            input: Vec::new(),
            inflated: 0,
            ended: false,
            names: AttachmentNames::default(),
        });
    }

    /// A byte of a stream's data, from the delimiter after `stream`. As Ghostscript does, the
    /// rest of that line is skipped: to a line feed, or a carriage return and a line feed after
    /// it, if one is.
    fn data(&mut self, b: u8) {
        let Some(stream) = &mut self.stream else {
            return;
        };
        match stream.at {
            DataStart::Line => match b {
                b'\n' => stream.at = DataStart::Data,
                b'\r' => stream.at = DataStart::CarriageReturn,
                _ => {}
            },
            DataStart::CarriageReturn | DataStart::Data => {
                let line_feed = stream.at == DataStart::CarriageReturn && b == b'\n';
                stream.at = DataStart::Data;
                if !line_feed && !stream.ended {
                    stream.input.push(b);
                    if stream.input.len() == INFLATE_BUFFER {
                        self.inflate();
                    }
                }
            }
        }
    }

    /// A stream's data ends: an object stream whose zlib data did not end counts as an
    /// attachment.
    fn stream_ends(&mut self) {
        self.inflate();
        if let Some(stream) = self.stream.take() {
            self.found |= !stream.ended;
        }
    }

    /// Inflates the data held, and what the inflate holds, as far as it goes. Data that does
    /// not inflate, or that would pass a cap, counts as an attachment.
    fn inflate(&mut self) {
        use miniz_oxide::inflate::stream::inflate;
        use miniz_oxide::{MZError, MZFlush, MZStatus};
        let Some(stream) = &mut self.stream else {
            return;
        };
        if self.out.is_empty() {
            self.out = vec![0; INFLATE_BUFFER];
        }
        let held = std::mem::take(&mut stream.input);
        let mut input = held.as_slice();
        while !stream.ended && !self.found {
            let room = (OBJECT_STREAM_MAX - stream.inflated)
                .min(OBJECT_STREAMS_MAX - self.inflated)
                .min(INFLATE_BUFFER as u64) as usize;
            if room == 0 {
                self.found = true;
                break;
            }
            let result = inflate(
                &mut stream.state,
                input,
                &mut self.out[..room],
                MZFlush::None,
            );
            input = &input[result.bytes_consumed..];
            let written = &self.out[..result.bytes_written];
            stream.inflated += written.len() as u64;
            self.inflated += written.len() as u64;
            self.found |= stream.names.feed(written);
            match result.status {
                Ok(MZStatus::StreamEnd) => stream.ended = true,
                // The inflate needs more data once nothing more goes in or comes out.
                Ok(_) | Err(MZError::Buf) => {
                    if result.bytes_consumed == 0 && result.bytes_written == 0 {
                        break;
                    }
                }
                Err(_) => self.found = true,
            }
        }
        stream.input = held;
        stream.input.clear();
    }
}

/// Counts the names `/ObjStm`, and the names `/Type` whose value is not a name, in a PDF's raw
/// bytes, read in parts of any size, each `#xx` read as the character it stands for, wherever
/// they are: in a string or a stream's data too.
#[derive(Default)]
struct RawObjectStreamNames {
    /// A `#`, and the hexadecimal digit after it if one came, not read yet.
    held: Vec<u8>,
    /// The last bytes read.
    last: [u8; 7],
    count: usize,
    /// The last name was `/Type`, with only whitespace after it.
    after_type: bool,
    /// The names `/Type` with a value that does not start with a slash, as a reference.
    other_types: usize,
}

impl RawObjectStreamNames {
    fn feed(&mut self, bytes: &[u8]) {
        for &b in bytes {
            self.byte(b);
        }
    }

    /// Reads `b`, each `#xx` read as [`unescape_names`] reads it.
    fn byte(&mut self, b: u8) {
        // A raw byte: `#2F` after `/Type` starts no name for the tokens.
        if self.after_type && !is_whitespace(b) {
            self.after_type = false;
            self.other_types += usize::from(b != b'/');
        }
        let hex = |b: u8| (b as char).to_digit(16);
        match (self.held.as_slice(), hex(b)) {
            ([], _) if b == b'#' => self.held.push(b),
            ([], _) => self.unescaped(b),
            ([_], Some(_)) => self.held.push(b),
            (&[_, high], Some(low)) => {
                self.held.clear();
                self.unescaped((hex(high).unwrap_or(0) * 16 + low) as u8);
            }
            _ => {
                for held in std::mem::take(&mut self.held) {
                    self.unescaped(held);
                }
                self.byte(b);
            }
        }
    }

    /// The next byte, with `#xx` read: a whitespace or a delimiter ends a name.
    fn unescaped(&mut self, b: u8) {
        let ends = is_whitespace(b) || b"()<>[]{}/%".contains(&b);
        if &self.last == b"/ObjStm" && ends {
            self.count += 1;
        }
        if &self.last[2..] == b"/Type" && ends {
            self.after_type = is_whitespace(b);
            self.other_types += usize::from(!is_whitespace(b) && b != b'/');
        }
        self.last.copy_within(1.., 0);
        self.last[6] = b;
    }
}

/// Reads `file` from its start, `chunk` bytes at a time, and gives each read to `stop`, which
/// returns whether to stop reading: whether it stopped before the end of the file.
fn read_until(
    file: &File,
    chunk: usize,
    mut stop: impl FnMut(&[u8]) -> bool,
) -> std::io::Result<bool> {
    let mut buffer = vec![0; chunk];
    let mut offset = 0;
    loop {
        let read = file.read_at(&mut buffer, offset)?;
        if read == 0 {
            return Ok(false);
        }
        offset += read as u64;
        if stop(&buffer[..read]) {
            return Ok(true);
        }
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

/// Whether the PDF in `file` is digitally signed (#135): it has a signature dictionary, one with
/// a `/ByteRange`, the bytes the signature covers, and either `/Type /Sig` (a signature) or
/// `/Type /DocTimeStamp` (a document time stamp), or, as the type is optional, `/Contents` (the
/// signature) and a `/Filter` or `/SubFilter` (its handler). An empty signature field, `/FT /Sig`
/// with no value, has no such dictionary: not signed. The bytes are read as tokens
/// ([`SignatureScan`]), a megabyte at a time.
fn is_signed(file: &File) -> std::io::Result<bool> {
    is_signed_in_reads(file, 1 << 20)
}

/// [`is_signed`], reading `file` `chunk` bytes at a time.
fn is_signed_in_reads(file: &File, chunk: usize) -> std::io::Result<bool> {
    let mut scan = SignatureScan::default();
    Ok(read_until(file, chunk, |read| scan.feed(read))? || scan.finish())
}

/// Runs the signature check on `bytes` at once and in reads of 1 to 7 bytes: each must give the
/// same answer, which it returns. For the PDF fuzz target (#135).
#[doc(hidden)]
pub fn fuzz_pdf_signature(bytes: &[u8]) -> bool {
    let in_reads = |chunk: usize| {
        let mut scan = SignatureScan::default();
        bytes.chunks(chunk).any(|read| scan.feed(read)) || scan.finish()
    };
    let whole = in_reads(bytes.len().max(1));
    for chunk in 1..=7 {
        assert_eq!(in_reads(chunk), whole, "a read of {chunk} bytes");
    }
    whole
}

/// The most dictionaries and arrays, one inside another, whose names [`SignatureScan`] follows;
/// deeper ones are only counted.
const MAX_NESTING: usize = 64;
/// The most bytes of a name or keyword kept: longer ones are none [`SignatureScan`] or
/// [`ObjectStreams`] looks for.
const MAX_TOKEN: usize = 64;

/// A PDF's bytes read token by token, in reads of any size, as Ghostscript reads them: a name's
/// `#xx` is the character it stands for, so `/T#79pe` is `/Type`; strings and comments hold no
/// names; and a stream's data, from the `stream` keyword to `endstream`, is not read as tokens.
#[derive(Default)]
struct Lexer {
    lex: Lex,
    /// The name or keyword being read, without its slash; at most [`MAX_TOKEN`] bytes.
    token: Vec<u8>,
    /// The token is longer than [`MAX_TOKEN`].
    long: bool,
    /// The last bytes of a stream's data, to find `endstream`.
    tail: [u8; 9],
}

/// A token [`Lexer`] read.
enum Token<'a> {
    /// A name, without its slash, each `#xx` read; empty when longer than [`MAX_TOKEN`].
    Name(&'a [u8]),
    /// A keyword or a number; empty when longer than [`MAX_TOKEN`].
    Keyword(&'a [u8]),
    /// A string, or a `{`, a `}` or a `)` outside a string: another value.
    Other,
    /// A dictionary, or an array, starts.
    Open { dictionary: bool },
    /// A dictionary, or an array, ends.
    Close { dictionary: bool },
    /// A byte of a stream's data: each from the delimiter after `stream` to the end of
    /// `endstream`.
    Data(u8),
    /// `endstream` ended a stream's data.
    EndStream,
}

/// Where [`Lexer`] is in the bytes.
#[derive(Default, Clone, Copy)]
enum Lex {
    /// Between tokens.
    #[default]
    Between,
    /// In a comment, to the end of its line.
    Comment,
    /// In a literal string: how many parentheses are open, and whether the byte before was a
    /// backslash.
    Literal { depth: usize, escaped: bool },
    /// In a hexadecimal string, to its `>`.
    Hex,
    /// In a name.
    Name,
    /// In a keyword or a number.
    Keyword,
    /// After a `<`: a dictionary starts with another, a hexadecimal string with anything else.
    Less,
    /// After a `>`: a dictionary ends with another.
    Greater,
    /// In a stream's data.
    Stream,
}

impl Lexer {
    /// Reads the byte `b`, giving `on` each token it ends.
    fn step(&mut self, b: u8, on: &mut impl FnMut(Token)) {
        match self.lex {
            Lex::Comment => {
                if matches!(b, b'\n' | b'\r') {
                    self.lex = Lex::Between;
                }
            }
            Lex::Literal { depth, escaped } => {
                self.lex = match b {
                    _ if escaped => Lex::Literal {
                        depth,
                        escaped: false,
                    },
                    b'\\' => Lex::Literal {
                        depth,
                        escaped: true,
                    },
                    b'(' => Lex::Literal {
                        depth: depth + 1,
                        escaped: false,
                    },
                    b')' if depth <= 1 => Lex::Between,
                    b')' => Lex::Literal {
                        depth: depth - 1,
                        escaped: false,
                    },
                    _ => Lex::Literal { depth, escaped },
                };
            }
            Lex::Hex => {
                if b == b'>' {
                    self.lex = Lex::Between;
                }
            }
            Lex::Less => {
                if b == b'<' {
                    on(Token::Open { dictionary: true });
                    self.lex = Lex::Between;
                } else {
                    on(Token::Other);
                    self.lex = Lex::Hex;
                    self.step(b, on);
                }
            }
            Lex::Greater => {
                self.lex = Lex::Between;
                if b == b'>' {
                    on(Token::Close { dictionary: true });
                } else {
                    self.step(b, on);
                }
            }
            Lex::Name | Lex::Keyword => {
                if is_whitespace(b) || b"()<>[]{}/%".contains(&b) {
                    self.end_token(on);
                    self.step(b, on);
                } else if self.token.len() < MAX_TOKEN {
                    self.token.push(b);
                } else {
                    self.long = true;
                }
            }
            Lex::Stream => {
                on(Token::Data(b));
                self.tail.copy_within(1.., 0);
                self.tail[8] = b;
                if &self.tail == b"endstream" {
                    self.lex = Lex::Between;
                    on(Token::EndStream);
                }
            }
            Lex::Between => match b {
                b'%' => self.lex = Lex::Comment,
                b'(' => {
                    on(Token::Other);
                    self.lex = Lex::Literal {
                        depth: 1,
                        escaped: false,
                    };
                }
                b'<' => self.lex = Lex::Less,
                b'>' => self.lex = Lex::Greater,
                b'[' => on(Token::Open { dictionary: false }),
                b']' => on(Token::Close { dictionary: false }),
                b'/' => self.lex = Lex::Name,
                b'{' | b'}' | b')' => on(Token::Other),
                _ if is_whitespace(b) => {}
                _ => {
                    self.lex = Lex::Keyword;
                    self.token.push(b);
                }
            },
        }
    }

    /// The name or keyword being read ends. After `stream`, a stream's data starts.
    fn end_token(&mut self, on: &mut impl FnMut(Token)) {
        let token = std::mem::take(&mut self.token);
        let long = std::mem::take(&mut self.long);
        match std::mem::take(&mut self.lex) {
            Lex::Name if long => on(Token::Name(b"")),
            Lex::Name => on(Token::Name(&unescape_names(&token))),
            _ if long => on(Token::Keyword(b"")),
            _ => {
                if token == b"stream" {
                    self.tail = [0; 9];
                    self.lex = Lex::Stream;
                }
                on(Token::Keyword(&token));
            }
        }
    }
}

/// A PDF's tokens ([`Lexer`]), read in reads of any size, to find a signature dictionary
/// ([`is_signed`]). Only a dictionary's own names count, not those in a dictionary or an array
/// inside it.
#[derive(Default)]
struct SignatureScan {
    lexer: Lexer,
    dictionaries: SignatureDictionaries,
}

/// The dictionaries [`SignatureScan`] read.
#[derive(Default)]
struct SignatureDictionaries {
    /// The dictionaries and arrays open, the innermost last.
    open: Vec<Open>,
    /// Those open past [`MAX_NESTING`].
    deeper: usize,
    signed: bool,
}

/// A dictionary or array open.
#[derive(Default, Clone, Copy)]
struct Open {
    dictionary: bool,
    /// The dictionary's last token was the name `/Type`.
    after_type: bool,
    /// The dictionary has `/Type /Sig` or `/Type /DocTimeStamp`.
    signature: bool,
    /// The dictionary has `/ByteRange`.
    byte_range: bool,
    /// The dictionary has `/Contents`.
    contents: bool,
    /// The dictionary has `/Filter` or `/SubFilter`.
    filter: bool,
}

impl SignatureScan {
    /// Reads the next bytes; whether a signature dictionary was found so far.
    fn feed(&mut self, bytes: &[u8]) -> bool {
        for &b in bytes {
            if self.dictionaries.signed {
                break;
            }
            self.lexer
                .step(b, &mut |token| self.dictionaries.token(token));
        }
        self.dictionaries.signed
    }

    /// The end of the file: a name or keyword it cuts ends there.
    fn finish(&mut self) -> bool {
        self.feed(b" ")
    }
}

impl SignatureDictionaries {
    fn token(&mut self, token: Token) {
        match token {
            Token::Name(name) => self.value(Some(name)),
            Token::Keyword(b"stream") | Token::Data(_) | Token::EndStream => {}
            Token::Keyword(_) | Token::Other => self.value(None),
            Token::Open { dictionary } => {
                self.value(None);
                self.push(dictionary);
            }
            Token::Close { dictionary } => self.pop(dictionary),
        }
    }

    /// A token in the innermost dictionary or array: a name, or another (None).
    fn value(&mut self, name: Option<&[u8]>) {
        if self.deeper > 0 {
            return;
        }
        let Some(open) = self.open.last_mut().filter(|open| open.dictionary) else {
            return;
        };
        let after_type = std::mem::take(&mut open.after_type);
        match name {
            Some(b"Sig" | b"DocTimeStamp") if after_type => open.signature = true,
            Some(b"Type") => open.after_type = true,
            Some(b"ByteRange") => open.byte_range = true,
            Some(b"Contents") => open.contents = true,
            Some(b"Filter" | b"SubFilter") => open.filter = true,
            _ => {}
        }
        self.signed |= open.byte_range && (open.signature || (open.contents && open.filter));
    }

    /// A dictionary or an array starts.
    fn push(&mut self, dictionary: bool) {
        if self.open.len() < MAX_NESTING && self.deeper == 0 {
            self.open.push(Open {
                dictionary,
                ..Open::default()
            });
        } else {
            self.deeper += 1;
        }
    }

    /// A dictionary or an array ends. One that does not match what is open ends nothing.
    fn pop(&mut self, dictionary: bool) {
        if self.deeper > 0 {
            self.deeper -= 1;
        } else if self
            .open
            .last()
            .is_some_and(|open| open.dictionary == dictionary)
        {
            self.open.pop();
        }
    }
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

/// How a preset, or a step of Fit under's ladder (#136), changes a PDF's images: the resolution,
/// in dots per inch, color and gray images are downsampled to (None: none is), monochrome ones
/// to twice that, and the JPEG QFactor of the images Ghostscript encodes (0.15 is near lossless,
/// 0.76 is Ghostscript's screen setting, 2.4 its lowest). Chroma is subsampled from 0.76 on.
/// None at Lossless, which changes no image.
#[derive(Debug, Clone, Copy, PartialEq)]
struct ImageSettings {
    resolution: Option<u32>,
    q_factor: f64,
    /// Every JPEG and JPEG 2000 image is encoded again, at `q_factor`, rather than copied as it
    /// is: Fit under's steps after the preset's own.
    recompress: bool,
    /// Every image above `resolution` is downsampled to it, not only those above 1.5 times it:
    /// Fit under's resolution steps.
    tight: bool,
}

impl ImageSettings {
    fn of(quality: Quality) -> Option<Self> {
        let (resolution, q_factor) = match quality.preset() {
            Preset::Lossless => return None,
            Preset::Balanced => (150, 0.4),
            Preset::Smallest => (100, 0.76),
        };
        Some(Self {
            resolution: Some(resolution),
            q_factor,
            recompress: false,
            tight: false,
        })
    }

    /// The chroma subsampling of the JPEGs Ghostscript encodes: none below 0.76.
    fn samples(&self) -> &'static str {
        if self.q_factor < 0.76 {
            "[1 1 1 1]"
        } else {
            "[2 1 1 2]"
        }
    }
}

/// One step of Fit under's ladder (#136): how it changes the images, and whether it lowers
/// their resolution below the preset's.
#[derive(Debug, Clone, Copy, PartialEq)]
struct FitStep {
    images: Option<ImageSettings>,
    downscaled: bool,
}

/// The JPEG QFactors of Fit under's quality steps, from the highest quality down.
const FIT_Q_FACTORS: [f64; 5] = [0.15, 0.4, 0.76, 1.3, 2.4];
/// The resolutions of Fit under's resolution steps, in dots per inch.
const FIT_RESOLUTIONS: [u32; 5] = [300, 200, 150, 100, 72];

/// Fit under's ladder for `quality` (#136): the preset's own shrink first, then each lower image
/// quality at the preset's resolution, every JPEG encoded again; then each resolution at or
/// below the preset's, at the lowest quality, every image above it downsampled. Only a
/// resolution below the preset's own is downscaled. Only images change: every step keeps text
/// and vectors as they are.
///
/// With a resolution of its own, the lowest quality is not a quality step: the resolution step
/// at the preset's resolution runs it, and downsamples every image above that resolution too,
/// so the quality step would only run Ghostscript again for a PDF a little larger.
fn fit_ladder(quality: Quality) -> Vec<FitStep> {
    let own = ImageSettings::of(quality);
    let resolution = own.and_then(|own| own.resolution);
    let own_q = own.map_or(0.0, |own| own.q_factor);
    let lowest = FIT_Q_FACTORS[FIT_Q_FACTORS.len() - 1];
    let step = |resolution, q_factor, tight, downscaled| FitStep {
        images: Some(ImageSettings {
            resolution,
            q_factor,
            recompress: true,
            tight,
        }),
        downscaled,
    };
    let mut steps = vec![FitStep {
        images: own,
        downscaled: false,
    }];
    let qualities = FIT_Q_FACTORS
        .into_iter()
        .filter(|&q| q > own_q && (resolution.is_none() || q < lowest));
    steps.extend(qualities.map(|q| step(resolution, q, false, false)));
    let resolutions = FIT_RESOLUTIONS
        .into_iter()
        .filter(|&r| resolution.is_none_or(|own| r <= own));
    steps.extend(resolutions.map(|r| {
        let downscaled = resolution.is_none_or(|own| r < own);
        step(Some(r), lowest, true, downscaled)
    }));
    steps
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
    step_args(ImageSettings::of(quality), policy)
}

/// [`ghostscript_args`] for images changed as `settings` say: a preset's, or a step of Fit
/// under's ladder ([`fit_ladder`]).
fn step_args(settings: Option<ImageSettings>, policy: MetadataPolicy) -> Vec<String> {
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
    ]
    .map(String::from)
    .into();
    let recompress = settings.is_some_and(|s| s.recompress);
    args.push(format!("-dPassThroughJPEGImages={}", !recompress));
    args.push(format!(
        "-dPassThroughJPXImages={}",
        !policy.remove_location && !recompress
    ));
    if !policy.keep_other {
        args.push("-dOmitXMP=true".into());
    }
    let resolution = settings.and_then(|s| s.resolution);
    for kind in ["Color", "Gray", "Mono"] {
        args.push(format!("-dDownsample{kind}Images={}", resolution.is_some()));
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
            if let Some(resolution) = resolution {
                for kind in ["Color", "Gray"] {
                    args.push(format!("-d{kind}ImageDownsampleType=/Bicubic"));
                    args.push(format!("-d{kind}ImageResolution={resolution}"));
                }
                args.push("-dMonoImageDownsampleType=/Subsample".into());
                args.push(format!("-dMonoImageResolution={}", 2 * resolution));
                if settings.tight {
                    for kind in ["Color", "Gray", "Mono"] {
                        args.push(format!("-d{kind}ImageDownsampleThreshold=1.0"));
                    }
                }
            }
            let dict = format!(
                "<< /QFactor {} /Blend 1 /HSamples {} /VSamples {} >>",
                settings.q_factor,
                settings.samples(),
                settings.samples()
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
                assert_keeps_text_and_vectors(&ghostscript_args(quality, policy));
            }
        }
    }

    /// `args` run SAFER with the pdfwrite device, which writes text, vectors and fonts as they
    /// are, and with nothing that rasterizes or turns pages.
    fn assert_keeps_text_and_vectors(args: &[String]) {
        assert!(has(args, "-dSAFER"), "{args:?}");
        assert_eq!(value(args, "DEVICE"), Some("pdfwrite"), "{args:?}");
        // Text drawn as paths or as pixels, a raster device or resolution, or SAFER off.
        for banned in [
            "NoOutputFonts",
            "NOSAFER",
            "DELAYSAFER",
            "FILTERTEXT",
            "FILTERVECTOR",
            "NOINTERPOLATE",
            "pdfimage",
        ] {
            assert!(
                !args.iter().any(|a| a.contains(banned)),
                "{banned} in {args:?}"
            );
        }
        assert!(!args.iter().any(|a| a.starts_with("-r")), "{args:?}");
        // Never turns pages around: a scan stays as the user saw it.
        assert_eq!(value(args, "AutoRotatePages"), Some("/None"));
    }

    /// Each step of Fit under's ladder (#136), as its arguments say: the color image
    /// resolution (None for no downsampling), the JPEG QFactor (None for none), whether it
    /// counts as downscaled, and whether JPEGs are encoded again rather than copied.
    fn ladder_of(quality: Quality) -> Vec<(Option<u32>, Option<f64>, bool, bool)> {
        fit_ladder(quality)
            .iter()
            .map(|step| {
                let args = step_args(step.images, MetadataPolicy::default());
                let resolution =
                    (value(&args, "DownsampleColorImages") == Some("true")).then(|| {
                        value(&args, "ColorImageResolution")
                            .unwrap()
                            .parse()
                            .unwrap()
                    });
                let q_factor = args
                    .iter()
                    .find_map(|a| a.split("/QFactor ").nth(1))
                    .map(|rest| rest.split(' ').next().unwrap().parse().unwrap());
                let copies_jpegs = value(&args, "PassThroughJPEGImages") == Some("true");
                (resolution, q_factor, step.downscaled, !copies_jpegs)
            })
            .collect()
    }

    /// The ladder starts at the preset's own shrink, then lowers the image quality at the
    /// preset's resolution, then lowers the resolution, 300 down to 72 dpi, at the lowest
    /// quality. Only a resolution below the preset's own counts as downscaled.
    #[test]
    fn the_fit_ladder_lowers_quality_first_then_resolution() {
        let lossless = ladder_of(Quality::Lossless);
        assert_eq!(
            lossless,
            [
                (None, None, false, false),
                (None, Some(0.15), false, true),
                (None, Some(0.4), false, true),
                (None, Some(0.76), false, true),
                (None, Some(1.3), false, true),
                (None, Some(2.4), false, true),
                (Some(300), Some(2.4), true, true),
                (Some(200), Some(2.4), true, true),
                (Some(150), Some(2.4), true, true),
                (Some(100), Some(2.4), true, true),
                (Some(72), Some(2.4), true, true),
            ]
        );
        assert_eq!(
            ladder_of(Quality::Balanced),
            [
                (Some(150), Some(0.4), false, false),
                (Some(150), Some(0.76), false, true),
                (Some(150), Some(1.3), false, true),
                (Some(150), Some(2.4), false, true),
                (Some(100), Some(2.4), true, true),
                (Some(72), Some(2.4), true, true),
            ]
        );
        assert_eq!(
            ladder_of(Quality::Smallest),
            [
                (Some(100), Some(0.76), false, false),
                (Some(100), Some(1.3), false, true),
                (Some(100), Some(2.4), false, true),
                (Some(72), Some(2.4), true, true),
            ]
        );
        // No two steps run Ghostscript with the same arguments.
        for quality in PRESETS {
            let args: Vec<_> = fit_ladder(quality)
                .iter()
                .map(|step| step_args(step.images, MetadataPolicy::default()))
                .collect();
            for (index, step) in args.iter().enumerate() {
                assert!(!args[..index].contains(step), "{quality:?}: {step:?}");
            }
        }
    }

    /// The app's hang guard counts the ladder's steps (`pdf_fit_steps`): 11 at Lossless, 6 at
    /// Balanced, 4 at Smallest.
    #[test]
    fn pdf_fit_steps_counts_the_ladder() {
        for (quality, count) in [
            (Quality::Lossless, 11),
            (Quality::Balanced, 6),
            (Quality::Smallest, 4),
        ] {
            assert_eq!(pdf_fit_steps(quality), count, "{quality:?}");
        }
    }

    /// The first step is the preset's own shrink, as a drop runs it; every step keeps text and
    /// vectors as they are.
    #[test]
    fn every_fit_step_keeps_text_and_vectors() {
        for quality in PRESETS {
            let ladder = fit_ladder(quality);
            for policy in policies() {
                assert_eq!(
                    step_args(ladder[0].images, policy),
                    ghostscript_args(quality, policy)
                );
                for step in &ladder {
                    let args = step_args(step.images, policy);
                    assert_keeps_text_and_vectors(&args);
                    if step.downscaled {
                        // Every image above the step's resolution is downsampled to it.
                        for kind in ["Color", "Gray", "Mono"] {
                            let threshold = format!("{kind}ImageDownsampleThreshold");
                            assert_eq!(value(&args, &threshold), Some("1.0"), "{args:?}");
                        }
                    }
                }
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
        pdf_with_object(attachment, None)
    }

    /// [`pdf_with`], with `object` as one more object, which nothing refers to, when there is
    /// one.
    fn pdf_with_object(attachment: Option<&[u8]>, object: Option<&[u8]>) -> Vec<u8> {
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
        objects.extend(object.map(<[u8]>::to_vec));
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
        shrink_as(pdf, policy, false)
    }

    /// [`shrink`], shrinking a signed PDF anyway when `shrink_signed` says so.
    fn shrink_as(
        pdf: &[u8],
        policy: MetadataPolicy,
        shrink_signed: bool,
    ) -> (Result<PdfOutcome, EngineError>, Vec<u8>) {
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
            shrink_signed,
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

    /// An escaped name, three times as long, is still found where reads cut it, wherever the
    /// cut is, with reads of every size from one byte to more than the bytes kept between them.
    #[test]
    fn an_escaped_attachment_name_that_reads_cut_is_found() {
        for name in [escaped("/FileAttachment"), escaped("/EmbeddedFile")] {
            for at in 0..130 {
                let mut pdf = vec![b' '; at];
                pdf.extend(name.as_bytes());
                pdf.extend(b" >>\n");
                for chunk in 1..=64 {
                    assert!(
                        attachment_in(&pdf, chunk),
                        "{name} at {at}, reads of {chunk} bytes"
                    );
                }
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

    /// `data` compressed with zlib, as `/FlateDecode` reads it.
    fn zlib(data: &[u8]) -> Vec<u8> {
        miniz_oxide::deflate::compress_to_vec_zlib(data, 6)
    }

    /// `objects`, each with its number, as an object stream's data: the numbers and offsets,
    /// then the objects. Also where the first object starts (`/First`).
    fn object_stream_data(objects: &[(usize, &[u8])]) -> (usize, Vec<u8>) {
        let (mut header, mut body) = (String::new(), Vec::new());
        for (number, object) in objects {
            header += &format!("{number} {} ", body.len());
            body.extend(*object);
            body.push(b'\n');
        }
        (header.len(), [header.into_bytes(), body].concat())
    }

    /// An object stream of `objects`, each with its number, compressed with zlib, with
    /// `entries` (its filter) in its dictionary.
    fn object_stream(entries: &str, objects: &[(usize, &[u8])]) -> Vec<u8> {
        let (first, data) = object_stream_data(objects);
        let n = objects.len();
        stream(
            &format!("/Type /ObjStm /N {n} /First {first} {entries}"),
            &zlib(&data),
        )
    }

    /// The filter of a plain Flate object stream.
    const FLATE: &str = "/Filter /FlateDecode";

    /// `objects` as a PDF, numbered from 1, after its header. Not one Ghostscript reads: for
    /// the attachment check, which reads only bytes.
    fn objects(objects: &[Vec<u8>]) -> Vec<u8> {
        let mut pdf = b"%PDF-1.7\n".to_vec();
        for (index, object) in objects.iter().enumerate() {
            pdf.extend(format!("{} 0 obj\n", index + 1).bytes());
            pdf.extend(object);
            pdf.extend(b"\nendobj\n");
        }
        pdf
    }

    /// Whether `bytes` have an attachment, the same when read at once and in reads of 1 to 7
    /// bytes.
    fn attachment_in_any_reads(bytes: &[u8]) -> bool {
        let whole = attachment_in(bytes, 1 << 20);
        for chunk in 1..=7 {
            assert_eq!(attachment_in(bytes, chunk), whole, "reads of {chunk} bytes");
        }
        whole
    }

    /// Ghostscript reads the objects in an object stream: an attachment named only there, in
    /// the compressed data, is found, its name written with escapes too.
    #[test]
    fn an_attachment_name_inside_an_object_stream_is_found() {
        for name in [
            "/EmbeddedFiles",
            "/FileAttachment",
            "/#45mbeddedFiles",
            &escaped("/EmbeddedFile"),
            &escaped("/FileAttachment"),
        ] {
            let attachment = format!("<< /Names << {name} 5 0 R >> /Subtype {name} >>");
            let pdf = objects(&[
                object_stream(FLATE, &[(2, b"<< /Type /Pages /Kids [] /Count 0 >>")]),
                object_stream(
                    FLATE,
                    &[
                        (3, b"<< /Type /Catalog /Pages 2 0 R >>"),
                        (4, attachment.as_bytes()),
                    ],
                ),
            ]);
            let unescaped = unescape_names(&pdf);
            for name in [&b"/EmbeddedFile"[..], b"/FileAttachment"] {
                assert!(
                    find_from(&unescaped, name, 0).is_none(),
                    "the name is compressed"
                );
            }
            assert!(attachment_in_any_reads(&pdf), "{name}");
        }
    }

    /// Object streams with no attachment name in them are no attachment, whichever end of line
    /// starts their data and however their type is written.
    #[test]
    fn object_streams_without_an_attachment_name_are_not_an_attachment() {
        let (first, data) = object_stream_data(&[
            (2, b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            (3, b"<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>"),
        ]);
        let data = zlib(&data);
        for (kind, eol) in [
            ("/ObjStm", "\n"),
            ("/ObjStm", "\r\n"),
            ("/ObjStm", "\r"),
            ("/Obj#53tm", "\n"),
        ] {
            let mut object = format!(
                "<</Type{kind}/N 2/First {first}/Filter/FlateDecode/Length {}>>stream{eol}",
                data.len()
            )
            .into_bytes();
            object.extend(&data);
            object.extend(b"\nendstream");
            let pdf = objects(&[object.clone(), object]);
            assert!(!attachment_in_any_reads(&pdf), "{kind} {eol:?}");
        }
    }

    /// An object stream the check cannot read counts as an attachment, so the PDF stays as it
    /// is: data that does not inflate or is cut short, a filter that is not Flate alone, and
    /// an object stream's dictionary in a string or in another stream's data.
    #[test]
    fn an_object_stream_that_cannot_be_checked_is_an_attachment() {
        let catalog: &[(usize, &[u8])] = &[(1, b"<< /Type /Catalog >>")];
        let (first, data) = object_stream_data(catalog);
        let raw = |entries: &str, data: &[u8]| {
            stream(
                &format!("/Type /ObjStm /N 1 /First {first} {entries}"),
                data,
            )
        };
        let compressed = zlib(&data);
        let hidden = "8 0 obj << /Type /ObjStm /N 1 /First 4 /Filter /FlateDecode >> stream\n";
        for object in [
            raw(FLATE, b"not zlib data"),
            raw(FLATE, &compressed[..compressed.len() - 3]),
            raw("", &data),
            object_stream("/Filter [/FlateDecode]", catalog),
            object_stream("/Filter /LZWDecode", catalog),
            object_stream("/Filter /Fl", catalog),
            object_stream("/Filter 9 0 R", catalog),
            object_stream(
                "/Filter /FlateDecode /DecodeParms << /Predictor 12 /Columns 4 >>",
                catalog,
            ),
            object_stream("/Filter /FlateDecode /Filter /FlateDecode", catalog),
            format!("<< /Title ({hidden}) >>").into_bytes(),
            stream("", hidden.as_bytes()),
        ] {
            let pdf = objects(&[object]);
            assert!(
                attachment_in_any_reads(&pdf),
                "{}",
                String::from_utf8_lossy(&pdf)
            );
        }
    }

    /// Ghostscript follows a reference to read a stream's `/Type`, so a stream whose `/Type` is
    /// not a name is read as an object stream: inflated when its filter is Flate alone, and an
    /// attachment otherwise. A `/Length` that is a reference, or wrong, hides no object either.
    #[test]
    fn a_stream_whose_type_is_not_a_name_is_read_as_an_object_stream() {
        let attached: &[(usize, &[u8])] = &[(1, b"<< /Names << /EmbeddedFiles 2 0 R >> >>")];
        let catalog: &[(usize, &[u8])] = &[(1, b"<< /Type /Catalog >>")];
        let referred = |entries: &str, objects: &[(usize, &[u8])]| {
            let (first, data) = object_stream_data(objects);
            stream(
                &format!("/Type 2 0 R /N 1 /First {first} {entries}"),
                &zlib(&data),
            )
        };
        let found =
            |object: Vec<u8>| attachment_in_any_reads(&objects(&[object, b"/ObjStm".into()]));
        assert!(found(referred(FLATE, attached)));
        assert!(!found(referred(FLATE, catalog)));
        assert!(found(referred("/Filter /LZWDecode", catalog)));
        // The check reads a stream's data to `endstream`, whatever its `/Length` is.
        let (first, data) = object_stream_data(attached);
        let mut object =
            format!("<< /Type /ObjStm /N 1 /First {first} {FLATE} /Length 9 0 R >>").into_bytes();
        object.extend(b"\nstream\n");
        object.extend(zlib(&data));
        object.extend(b"\nendstream");
        assert!(found(object));
        // Ghostscript finds objects by their offsets and reads a stream's `/Length` bytes, so
        // `endstream (` in a stream's data hides the next object's tokens in a string, not
        // from Ghostscript: a `/Type` not a name in the raw bytes that the tokens do not read
        // counts as an attachment.
        let hiding = stream("", b"endstream (");
        let pdf = objects(&[hiding, referred(FLATE, attached), b") /ObjStm".into()]);
        assert!(attachment_in_any_reads(&pdf));
    }

    /// [`ObjectStreams`] after it read `bytes` at once.
    fn object_streams_of(bytes: &[u8]) -> ObjectStreams {
        let mut streams = ObjectStreams::default();
        streams.feed(bytes);
        streams.finish();
        streams
    }

    /// An object stream that inflates past its cap, or object streams that together pass the
    /// file's, count as an attachment. The inflate stops at the cap, through a buffer of a fixed
    /// size: a zlib bomb never inflates whole.
    #[test]
    fn object_streams_that_inflate_past_a_cap_are_an_attachment() {
        let spaces = |size: u64| {
            let data = zlib(&vec![b' '; size as usize]);
            stream(&format!("/Type /ObjStm /N 1 /First 4 {FLATE}"), &data)
        };
        let bomb = objects(&[spaces(OBJECT_STREAM_MAX + (1 << 20))]);
        assert!(attachment_in_any_reads(&bomb));
        let streams = object_streams_of(&bomb);
        assert_eq!(streams.check.inflated, OBJECT_STREAM_MAX);
        assert_eq!(streams.check.out.len(), INFLATE_BUFFER);

        let under = OBJECT_STREAM_MAX - (1 << 20);
        let pdf = objects(&[spaces(under)]);
        assert!(!attachment_in(&pdf, 1 << 20));
        assert_eq!(object_streams_of(&pdf).check.inflated, under);

        let pdf = objects(&vec![spaces(under); 5]);
        assert!(attachment_in(&pdf, 1 << 20));
        assert!(attachment_in(&pdf, 7));
        assert_eq!(object_streams_of(&pdf).check.inflated, OBJECT_STREAMS_MAX);
    }

    /// [`pdf_with`]'s PDF, its attachment named only in a Flate object stream: the catalog, the
    /// page tree, the page and the attached file's spec are in it, objects are found through a
    /// cross-reference stream, and the attached file's stream has no `/Type`. Offsets are worked
    /// out, so Ghostscript reads it with no repair.
    fn pdf_with_object_stream(attachment: Option<&[u8]>) -> Vec<u8> {
        let names = if attachment.is_some() {
            " /Names << /EmbeddedFiles << /Names [(photo.jpg) 5 0 R] >> >>"
        } else {
            ""
        };
        let catalog = format!("<< /Type /Catalog /Pages 2 0 R{names} >>");
        let spec: &[u8] = match attachment {
            Some(_) => b"<< /Type /Filespec /F (photo.jpg) /UF (photo.jpg) /EF << /F 6 0 R >> >>",
            None => b"null",
        };
        let compressed: [(usize, &[u8]); 4] = [
            (1, catalog.as_bytes()),
            (2, b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            (
                3,
                b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Contents 4 0 R \
                  /Resources << /XObject << /Im0 7 0 R >> >> >>",
            ),
            (5, spec),
        ];
        let pixels = vec![128u8; 200 * 200];
        let plain = [
            (4, stream("", b"q 200 0 0 200 0 0 cm /Im0 Do Q")),
            (
                6,
                attachment.map_or(b"null".to_vec(), |file| stream("", file)),
            ),
            (
                7,
                stream(
                    "/Type /XObject /Subtype /Image /Width 200 /Height 200 \
                     /ColorSpace /DeviceGray /BitsPerComponent 8",
                    &pixels,
                ),
            ),
            (8, object_stream(FLATE, &compressed)),
        ];
        let mut pdf = b"%PDF-1.7\n".to_vec();
        // Each object's cross-reference entry: its type, then two fields (/W [1 4 2]).
        let mut entries = vec![(0u8, 0u32, 65535u16); 10];
        for (index, (number, _)) in compressed.iter().enumerate() {
            entries[*number] = (2, 8, index as u16);
        }
        for (number, object) in plain {
            entries[number] = (1, pdf.len() as u32, 0);
            pdf.extend(format!("{number} 0 obj\n").bytes());
            pdf.extend(object);
            pdf.extend(b"\nendobj\n");
        }
        let xref = pdf.len();
        entries[9] = (1, xref as u32, 0);
        let mut table = Vec::new();
        for (kind, field, generation) in entries {
            table.push(kind);
            table.extend(field.to_be_bytes());
            table.extend(generation.to_be_bytes());
        }
        pdf.extend(b"9 0 obj\n");
        pdf.extend(stream(
            "/Type /XRef /Size 10 /W [1 4 2] /Root 1 0 R",
            &table,
        ));
        pdf.extend(format!("\nendobj\nstartxref\n{xref}\n%%EOF\n").bytes());
        pdf
    }

    /// With Remove location on, a PDF whose attachment is named only in an object stream stays
    /// as it is: Ghostscript does not run, and nothing is written.
    #[test]
    fn with_remove_location_on_an_attachment_in_an_object_stream_stays_as_it_is() {
        let photo = b"\xFF\xD8\xFF\xE1 a photo with a GPS location \xFF\xD9";
        let pdf = pdf_with_object_stream(Some(photo));
        for name in [&b"/EmbeddedFile"[..], b"/FileAttachment"] {
            assert!(find_from(&pdf, name, 0).is_none());
        }
        let (outcome, written) = shrink(&pdf, MetadataPolicy::default());
        assert_eq!(outcome.unwrap(), PdfOutcome::HasAttachment);
        assert!(written.is_empty());
    }

    /// With Remove location on, a PDF with object streams and no attachment still shrinks.
    #[test]
    fn with_remove_location_on_a_pdf_with_object_streams_and_no_attachment_shrinks() {
        let (outcome, written) = shrink(&pdf_with_object_stream(None), MetadataPolicy::default());
        assert_eq!(
            outcome.unwrap(),
            PdfOutcome::Shrunk {
                size: written.len() as u64
            }
        );
    }

    /// A signature dictionary as a signing app writes it: a type, the bytes the signature covers
    /// and the signature, a hexadecimal string that the byte range leaves out.
    const SIGNATURE: &[u8] =
        b"<< /Type /Sig /Filter /Adobe.PPKLite /SubFilter /adbe.pkcs7.detached \
        /ByteRange [0 840 1866 310] /Contents <3082 0a1b ff00> /M (D:20261216120000Z) >>";

    /// Whether `bytes`, in a file, are signed, read `chunk` bytes at a time.
    fn signed_in(bytes: &[u8], chunk: usize) -> bool {
        let folder = std::env::temp_dir().join(format!(
            "scrunch-signature-test-{}-{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        std::fs::create_dir_all(&folder).unwrap();
        std::fs::write(folder.join("in.pdf"), bytes).unwrap();
        let found = is_signed_in_reads(&File::open(folder.join("in.pdf")).unwrap(), chunk);
        std::fs::remove_dir_all(&folder).unwrap();
        found.unwrap()
    }

    /// `body` as object 9 of a PDF, after its header.
    fn object(body: &[u8]) -> Vec<u8> {
        [b"%PDF-1.7\n9 0 obj\n", body, b"\nendobj\n"].concat()
    }

    /// A signature, or a document time stamp, with the byte range before or after its type, is a
    /// signed PDF.
    #[test]
    fn a_signature_dictionary_makes_a_pdf_signed() {
        for body in [
            SIGNATURE,
            b"<< /Type /DocTimeStamp /SubFilter /ETSI.RFC3161 /ByteRange [0 10 20 30] /Contents <00> >>",
            b"<</ByteRange[0 10 20 30]/Contents<00>/Type/Sig>>",
        ] {
            assert!(signed_in(&object(body), 1 << 20), "{}", String::from_utf8_lossy(body));
        }
    }

    /// An empty signature field, a signature type with no byte range, a byte range in another
    /// dictionary, and those names in a string, a comment or a stream's data are not signed.
    #[test]
    fn a_pdf_without_a_signature_dictionary_is_not_signed() {
        for body in [
            &b"<< /FT /Sig /T (Signature1) /Type /Annot /Subtype /Widget /Rect [0 0 0 0] >>"[..],
            b"<< /Type /Sig /Contents <00> >>",
            b"<< /Type /SigRef /ByteRange [0 1 2 3] >>",
            b"<< /Type /Sig /Ref << /ByteRange [0 1 2 3] >> >>",
            b"<< /Type /Sig /V [ /ByteRange ] >>",
            b"<< /Type /Annot /Sig 1 /ByteRange [0 1 2 3] >>",
            b"<< /T (/Type /Sig /ByteRange [0 1 2 3]) >>",
            b"<< /Type /Sig\n% /ByteRange [0 1 2 3]\n>>",
            b"<< /Length 30 >>\nstream\n<< /Type /Sig /ByteRange [] >>\nendstream",
        ] {
            assert!(
                !signed_in(&object(body), 1 << 20),
                "{}",
                String::from_utf8_lossy(body)
            );
        }
    }

    /// Ghostscript reads `#xx` in a name as the character: names written so still sign.
    #[test]
    fn a_signature_dictionary_written_with_escapes_is_found() {
        let names = [
            "/T#79pe /#53ig /Byte#52ange".to_string(),
            format!(
                "{} {} {}",
                escaped("/Type"),
                escaped("/Sig"),
                escaped("/ByteRange")
            ),
            format!(
                "{} {} /ByteRange",
                escaped("/Type"),
                escaped("/DocTimeStamp")
            ),
        ];
        for names in names {
            let body = format!("<< {names} [0 1 2 3] >>");
            assert!(signed_in(&object(body.as_bytes()), 1 << 20), "{names}");
        }
        assert!(!signed_in(
            &object(b"<< /Type /Si#68 /ByteRange [0 1 2 3] >>"),
            1 << 20
        ));
    }

    /// A signature dictionary is found wherever two reads cut it, and when it is longer than a
    /// read, as a large signature makes it.
    #[test]
    fn a_signature_dictionary_that_reads_cut_is_found() {
        let pdf = object(SIGNATURE);
        for chunk in 1..=pdf.len() {
            assert!(signed_in(&pdf, chunk), "reads of {chunk} bytes");
        }
        let escaped = object(format!("<< {} /Sig /ByteRange [] >>", escaped("/Type")).as_bytes());
        for chunk in 1..=40 {
            assert!(signed_in(&escaped, chunk), "reads of {chunk} bytes");
        }
        let long = format!(
            "<< /Type /Sig /Contents <{}> /ByteRange [0 1 2 3] >>",
            "0a".repeat(20_000)
        );
        assert!(signed_in(&object(long.as_bytes()), 64));
    }

    /// A signature dictionary with no type, which the PDF standard allows: a byte range, the
    /// signature and the handler that made it.
    const TYPELESS_SIGNATURE: &[u8] = b"<< /Filter /Adobe.PPKLite /SubFilter /adbe.pkcs7.detached \
        /ByteRange [0 840 1866 310] /Contents <3082 0a1b ff00> >>";

    /// A signature dictionary with no `/Type`, with a byte range, a signature and a filter or a
    /// subfilter, is a signed PDF.
    #[test]
    fn a_signature_dictionary_with_no_type_makes_a_pdf_signed() {
        for body in [
            TYPELESS_SIGNATURE,
            b"<< /Filter /Adobe.PPKLite /ByteRange [0 10 20 30] /Contents <00> >>",
            b"<</Contents<00>/SubFilter/ETSI.RFC3161/ByteRange[0 10 20 30]>>",
        ] {
            assert!(
                signed_in(&object(body), 1 << 20),
                "{}",
                String::from_utf8_lossy(body)
            );
        }
    }

    /// With no `/Type /Sig`, a byte range alone, or without a signature or a filter in the same
    /// dictionary, is not signed.
    #[test]
    fn a_byte_range_without_a_signature_and_a_filter_is_not_signed() {
        for body in [
            &b"<< /ByteRange [0 1 2 3] >>"[..],
            b"<< /ByteRange [0 1 2 3] /Contents <00> >>",
            b"<< /ByteRange [0 1 2 3] /Filter /Adobe.PPKLite >>",
            b"<< /ByteRange [0 1 2 3] /Filter /Adobe.PPKLite /V << /Contents <00> >> >>",
            b"<< /ByteRange [0 1 2 3] /Contents <00> /V [ /SubFilter ] >>",
            b"<< /ByteRange [0 1 2 3] /Contents <00> /T (/Filter) >>",
        ] {
            assert!(
                !signed_in(&object(body), 1 << 20),
                "{}",
                String::from_utf8_lossy(body)
            );
        }
    }

    /// A signature dictionary with no type is found wherever reads cut it, and with its names
    /// written with escapes.
    #[test]
    fn a_signature_dictionary_with_no_type_that_reads_cut_or_escapes_is_found() {
        let pdf = object(TYPELESS_SIGNATURE);
        for chunk in 1..=pdf.len() {
            assert!(signed_in(&pdf, chunk), "reads of {chunk} bytes");
        }
        let names = format!(
            "<< {} /x {} [0 1 2 3] {} <00> >>",
            escaped("/SubFilter"),
            escaped("/ByteRange"),
            escaped("/Contents")
        );
        let escaped = object(names.as_bytes());
        for chunk in [1, 2, 3, 7, 40, 1 << 20] {
            assert!(signed_in(&escaped, chunk), "reads of {chunk} bytes");
        }
        assert!(signed_in(
            &object(b"<< /F#69lter /x /Byte#52ange [] /#43ontents <00> >>"),
            1 << 20
        ));
    }

    /// A PDF cut short anywhere, or bytes that are no PDF, never stop the check: it answers.
    #[test]
    fn a_truncated_or_malformed_pdf_never_stops_the_check() {
        let pdf = object(SIGNATURE);
        for end in 0..pdf.len() {
            fuzz_pdf_signature(&pdf[..end]);
        }
        let junk: [&[u8]; 9] = [
            &b"<<".repeat(10_000),
            &b">>]]".repeat(10_000),
            &b"[".repeat(10_000),
            &b"((((\\".repeat(1_000),
            b"/#",
            b"/#4",
            b"<< /Type /Sig /ByteRange",
            b"stream\n<< /Type /Sig /ByteRange [] >>",
            &[0xFF, 0x00, b'<', b'>', b'#', b'/', 0x80, b')', b'%'],
        ];
        for bytes in junk {
            fuzz_pdf_signature(bytes);
        }
        // Cut right after its byte range, the dictionary is still a signature.
        assert!(fuzz_pdf_signature(b"<< /Type /Sig /ByteRange"));
        assert!(!fuzz_pdf_signature(
            b"stream\n<< /Type /Sig /ByteRange [] >>"
        ));
    }

    /// A signed PDF stays as it is: nothing is written, whatever the policy. Asked to shrink it
    /// anyway, it shrinks, and the signature becomes invalid.
    #[test]
    fn a_signed_pdf_stays_as_it_is_unless_asked_to_shrink_anyway() {
        let pdf = pdf_with_object(None, Some(SIGNATURE));
        for policy in policies() {
            let (outcome, written) = shrink(&pdf, policy);
            assert_eq!(outcome.unwrap(), PdfOutcome::Signed);
            assert!(written.is_empty());
        }

        let (outcome, written) = shrink_as(&pdf, MetadataPolicy::default(), true);
        assert_eq!(
            outcome.unwrap(),
            PdfOutcome::Shrunk {
                size: written.len() as u64
            }
        );
    }

    /// A PDF with an empty signature field, which no one signed, shrinks.
    #[test]
    fn a_pdf_with_an_empty_signature_field_shrinks() {
        let field = b"<< /FT /Sig /T (Signature1) /Type /Annot /Subtype /Widget /Rect [0 0 0 0] >>";
        let (outcome, written) = shrink(
            &pdf_with_object(None, Some(field)),
            MetadataPolicy::default(),
        );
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

    /// `objects` as a PDF, object `n` at index `n - 1`, with the catalog first. Offsets are
    /// worked out, so Ghostscript reads it with no repair.
    fn assemble(objects: &[Vec<u8>]) -> Vec<u8> {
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

    /// A stream object of `data` with `dictionary`'s entries and its length.
    fn stream(dictionary: &str, data: &[u8]) -> Vec<u8> {
        let mut object =
            format!("<< {dictionary} /Length {} >>\nstream\n", data.len()).into_bytes();
        object.extend(data);
        object.extend(b"\nendstream");
        object
    }

    /// The CMap of [`pdf_of_pages`]'s OCR font: each code from space to tilde is its own
    /// Unicode character, as an OCR tool's font maps its glyphs to the text it read.
    const OCR_TO_UNICODE: &[u8] = b"/CIDInit /ProcSet findresource begin 12 dict begin begincmap \
        /CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def \
        /CMapName /Adobe-Identity-UCS def /CMapType 2 def \
        1 begincodespacerange <00> <FF> endcodespacerange \
        1 beginbfrange <20> <7E> <0020> endbfrange \
        endcmap CMapName currentdict /CMap defineresource pop end end";

    /// Letter pages, each with `content` drawn and a line of Helvetica text, "Scanned page N",
    /// over the image `images` gives for it, when it gives one, then the page's OCR text,
    /// "Words read on page N", invisible (`3 Tr`) in a font with a ToUnicode map, as a scanned
    /// page with its text layer is.
    fn pdf_of_pages(
        pages: usize,
        mut image: impl FnMut(usize) -> Option<(u32, u32, Vec<u8>)>,
        content: &[u8],
    ) -> Vec<u8> {
        let mut objects = vec![
            b"<< /Type /Catalog /Pages 2 0 R >>".to_vec(),
            Vec::new(),
            b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>".to_vec(),
            b"<< /Type /Font /Subtype /Type1 /BaseFont /Courier /Encoding /WinAnsiEncoding \
               /ToUnicode 5 0 R >>"
                .to_vec(),
            stream("", OCR_TO_UNICODE),
        ];
        let mut kids = Vec::new();
        for page in 1..=pages {
            let first = objects.len() + 1;
            kids.push(format!("{first} 0 R"));
            let mut drawn = Vec::new();
            let mut xobjects = String::new();
            if let Some((width, height, jpeg)) = image(page) {
                xobjects = format!("/XObject << /Im0 {} 0 R >>", first + 2);
                drawn.extend(b"q 612 0 0 792 0 0 cm /Im0 Do Q\n");
                objects.push(Vec::new());
                objects.push(Vec::new());
                objects.push(stream(
                    &format!(
                        "/Type /XObject /Subtype /Image /Width {width} /Height {height} \
                         /ColorSpace /DeviceGray /BitsPerComponent 8 /Filter /DCTDecode"
                    ),
                    &jpeg,
                ));
            } else {
                objects.push(Vec::new());
                objects.push(Vec::new());
            }
            drawn.extend(content);
            drawn.extend(format!("BT /F1 18 Tf 72 720 Td (Scanned page {page}) Tj ET\n").bytes());
            drawn.extend(format!("BT 3 Tr /F2 12 Tf 72 600 Td ({}) Tj ET", ocr_text(page)).bytes());
            objects[first - 1] = format!(
                "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents {} 0 R \
                 /Resources << /Font << /F1 3 0 R /F2 4 0 R >> {xobjects} >> >>",
                first + 1
            )
            .into_bytes();
            objects[first] = stream("", &drawn);
        }
        objects[1] = format!(
            "<< /Type /Pages /Kids [{}] /Count {pages} >>",
            kids.join(" ")
        )
        .into_bytes();
        assemble(&objects)
    }

    /// The OCR text [`pdf_of_pages`] puts on `page`, invisible.
    fn ocr_text(page: usize) -> String {
        format!("Words read on page {page}")
    }

    /// Numbers from a seed, the same on every run.
    struct Noise(u64);

    impl Noise {
        fn next(&mut self) -> u32 {
            self.0 = self
                .0
                .wrapping_mul(6364136223846793005)
                .wrapping_add(1442695040888963407);
            (self.0 >> 33) as u32
        }
    }

    /// A scanned page at 200 dpi: gray paper with grain, as a high-quality JPEG, about 2 MB.
    fn scanned_page(seed: usize) -> (u32, u32, Vec<u8>) {
        use crate::budget::Deadline;
        use crate::jpeg_encode::{Image, JpegEncoder, encode};
        let (width, height) = (1700u32, 2200u32);
        let mut noise = Noise(seed as u64 + 1);
        let pixels: Vec<u8> = (0..width * height)
            .map(|i| (100 + (i / width) % 60 + noise.next() % 90) as u8)
            .collect();
        let image = Image {
            pixels: &pixels,
            width,
            height,
            gray: true,
        };
        let jpeg = encode(&image, 95, &[], JpegEncoder::Jpegli, &Deadline::new(None)).unwrap();
        (width, height, jpeg)
    }

    /// A scanned PDF of at least 40 MB: pages of [`scanned_page`] images, each with its text.
    fn scanned_pdf() -> (Vec<u8>, usize) {
        let images: Vec<_> = (1..)
            .map(scanned_page)
            .scan(0, |total, page| {
                let more = *total < 40_000_000;
                *total += page.2.len();
                more.then_some(page)
            })
            .collect();
        let pages = images.len();
        let mut images = images.into_iter();
        (pdf_of_pages(pages, |_| images.next(), b""), pages)
    }

    /// Runs [`fit_with`] on `pdf` through files in a new folder, as [`shrink_as`] does: what
    /// it gave, the output, and the steps it ran. `cancel_after` cancels after that step.
    fn fit_in_files(
        pdf: &[u8],
        limit: u64,
        quality: Quality,
        shrink_signed: bool,
        cancel_after: Option<usize>,
    ) -> (Result<PdfFit, EngineError>, Vec<u8>, Vec<usize>) {
        fit_in_files_timed(pdf, limit, quality, shrink_signed, cancel_after, |_| {})
    }

    /// [`fit_in_files`], calling `on_step` with each step's index once it ran.
    fn fit_in_files_timed(
        pdf: &[u8],
        limit: u64,
        quality: Quality,
        shrink_signed: bool,
        cancel_after: Option<usize>,
        mut on_step: impl FnMut(usize),
    ) -> (Result<PdfFit, EngineError>, Vec<u8>, Vec<usize>) {
        use std::os::fd::AsRawFd;
        let folder = std::env::temp_dir().join(format!(
            "scrunch-pdf-fit-test-{}-{:?}",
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
        let cancellation = Cancellation::new();
        if cancel_after == Some(usize::MAX) {
            cancellation.cancel();
        }
        let mut ran = Vec::new();
        let fit = fit_with(
            input.as_raw_fd(),
            output.as_raw_fd(),
            limit,
            &fit_ladder(quality),
            MetadataPolicy::default(),
            shrink_signed,
            &cancellation,
            |step| {
                ran.push(step);
                on_step(step);
                if cancel_after == Some(step) {
                    cancellation.cancel();
                }
            },
        );
        let written = std::fs::read(folder.join("out.pdf")).unwrap();
        std::fs::remove_dir_all(&folder).unwrap();
        (fit, written, ran)
    }

    /// Every stream's data in `pdf`, inflated when it is Flate. The engine's Ghostscript has
    /// no text device, so the tests read a PDF's text and fonts here.
    fn streams(pdf: &[u8]) -> Vec<Vec<u8>> {
        let mut streams = Vec::new();
        let mut at = 0;
        while let Some(found) = find_from(pdf, b"stream\n", at) {
            at = found + b"stream\n".len();
            let Some(end) = find_from(pdf, b"endstream", at) else {
                break;
            };
            let dictionary = &pdf[found.saturating_sub(200)..found];
            let data = &pdf[at..end];
            let inflated = find_from(dictionary, b"/FlateDecode", 0)
                .and_then(|_| miniz_oxide::inflate::decompress_to_vec_zlib(data).ok());
            streams.push(inflated.unwrap_or_else(|| data.to_vec()));
            at = end + b"endstream".len();
        }
        streams
    }

    /// The text each page's content stream of `pdf` shows, as a text layer is selected and
    /// copied: the strings its text operators show, joined, with no spaces.
    fn page_texts(pdf: &[u8]) -> Vec<String> {
        page_contents(pdf)
            .iter()
            .map(|content| text_of(content))
            .collect()
    }

    /// The strings `content` shows, joined, with no spaces.
    fn text_of(content: &[u8]) -> String {
        shown_strings(content).replace(' ', "")
    }

    /// Each page's content stream in `pdf`: the streams with text operators and text.
    fn page_contents(pdf: &[u8]) -> Vec<Vec<u8>> {
        streams(pdf)
            .into_iter()
            .filter(|content| find_from(content, b"BT", 0).is_some())
            // An image's or a font's bytes can hold "BT" too.
            .filter(|content| {
                let text = text_of(content);
                !text.is_empty() && text.bytes().all(|b| b.is_ascii_alphanumeric())
            })
            .collect()
    }

    /// The literal and hexadecimal strings in a content stream, joined.
    fn shown_strings(content: &[u8]) -> String {
        let mut text = Vec::new();
        let mut i = 0;
        while i < content.len() {
            match content[i] {
                b'(' => {
                    let mut depth = 1;
                    i += 1;
                    while i < content.len() && depth > 0 {
                        match content[i] {
                            b'\\' => {
                                i += 1;
                                text.extend(content.get(i));
                            }
                            b'(' => {
                                depth += 1;
                                text.push(b'(');
                            }
                            b')' => {
                                depth -= 1;
                                if depth > 0 {
                                    text.push(b')');
                                }
                            }
                            b => text.push(b),
                        }
                        i += 1;
                    }
                }
                b'<' if content.get(i + 1) != Some(&b'<') => {
                    let close = find_from(content, b">", i).unwrap_or(content.len());
                    let digits: Vec<u8> = content[i + 1..close]
                        .iter()
                        .copied()
                        .filter(u8::is_ascii_hexdigit)
                        .collect();
                    for pair in digits.chunks(2) {
                        let pair = std::str::from_utf8(pair).unwrap();
                        text.push(u8::from_str_radix(&format!("{pair:0<2}"), 16).unwrap());
                    }
                    i = close + 1;
                }
                b'<' => i += 2,
                _ => i += 1,
            }
        }
        String::from_utf8_lossy(&text).into_owned()
    }

    /// The issue's case (#136): a 40 MB scanned PDF, whose preset's own shrink copies its JPEGs
    /// and stays over the limit, fits under 25 MB at a lower quality, with every page and its
    /// text still there as text. The OCR text stays invisible on every page, in a font that
    /// keeps its ToUnicode map, so it is still selected and copied as the words read.
    #[test]
    fn a_large_scanned_pdf_fits_under_25_mb_with_every_page_and_its_text() {
        let (pdf, pages) = scanned_pdf();
        assert!(pdf.len() >= 40_000_000, "{} bytes", pdf.len());
        let limit = 25_000_000;
        let (fit, written, ran) = fit_in_files(&pdf, limit, Quality::Balanced, false, None);
        let fit = fit.unwrap();
        assert!(matches!(fit.outcome, FitOutcome::Fitted { .. }), "{fit:?}");
        assert_eq!(fit.size, Some(written.len() as u64));
        assert!(fit.size.unwrap() <= limit, "{:?} bytes", fit.size);
        // The preset's own shrink was too large: a lower quality fitted.
        assert!(ran.len() >= 2, "{ran:?}");
        // Every page, with its text still text, in a font: selectable as it was.
        let texts = page_texts(&written);
        let expected: Vec<String> = (1..=pages)
            .map(|page| format!("Scannedpage{page}{}", ocr_text(page).replace(' ', "")))
            .collect();
        assert_eq!(texts, expected);
        let objects: Vec<_> = [written.clone()]
            .into_iter()
            .chain(streams(&written))
            .collect();
        let has = |key: &[u8]| objects.iter().any(|b| find_from(b, key, 0).is_some());
        assert!(has(b"/BaseFont"));
        // What each page shows after `3 Tr` is its OCR text, all of it.
        for (page, content) in (1..).zip(page_contents(&written)) {
            let invisible =
                find_from(&content, b"3 Tr", 0).unwrap_or_else(|| panic!("page {page}: no 3 Tr"));
            let ocr = text_of(&content[invisible..]);
            assert_eq!(ocr, ocr_text(page).replace(' ', ""), "page {page}");
        }
        // The OCR font's ToUnicode map: each character of the OCR text is still its own
        // Unicode character, one by one or in the fixture's whole range.
        assert!(has(b"/ToUnicode"));
        let cmaps: Vec<String> = objects
            .iter()
            .filter(|b| find_from(b, b"begincmap", 0).is_some())
            .map(|b| {
                String::from_utf8_lossy(b)
                    .to_uppercase()
                    .replace([' ', '\n'], "")
            })
            .collect();
        let maps = |c: u8| {
            let one = format!("<{c:02X}><00{c:02X}>");
            let range = format!("<{c:02X}><{c:02X}><00{c:02X}>");
            cmaps.iter().any(|cmap| {
                cmap.contains("<20><7E><0020>") || cmap.contains(&one) || cmap.contains(&range)
            })
        };
        for c in "Words read on page 0123456789".bytes() {
            assert!(maps(c), "{:?} in {cmaps:?}", c as char);
        }
    }

    /// Measures Fit under's ladder on the 40 MB scan (#136; ADR-0002's amendment for its hang
    /// guard): each step's time and the whole ladder's, at each preset, with a limit no step
    /// meets, so every step runs. Run it in release mode on an idle machine.
    #[test]
    #[ignore = "benchmark; run in release mode with --ignored --nocapture"]
    fn fit_ladder_steps_on_a_40_mb_scan() {
        use std::time::Instant;
        let (pdf, pages) = scanned_pdf();
        println!("{} bytes, {pages} pages", pdf.len());
        for quality in PRESETS {
            let start = Instant::now();
            let mut last = start;
            let mut slowest = 0.0f64;
            let (fit, _, ran) = fit_in_files_timed(&pdf, 1, quality, false, None, |step| {
                let took = last.elapsed().as_secs_f64();
                last = Instant::now();
                slowest = slowest.max(took);
                println!("{quality:?} step {step}: {took:.1} s");
            });
            assert_eq!(fit.unwrap().outcome, FitOutcome::DoesNotFit);
            let total = start.elapsed().as_secs_f64();
            println!(
                "{quality:?}: {} steps in {total:.1} s, slowest {slowest:.1} s",
                ran.len()
            );
        }
    }

    /// A PDF of vector drawings, which no image step makes smaller, cannot fit under 1 MB:
    /// every step runs, and nothing is written. Its vectors stay vectors.
    #[test]
    fn a_pdf_that_cannot_fit_under_1_mb_writes_nothing() {
        let mut noise = Noise(7);
        let mut drawing = Vec::new();
        for _ in 0..150_000 {
            let mut at = || noise.next() % 600;
            drawing.extend(format!("{} {} m {} {} l S\n", at(), at(), at(), at()).bytes());
        }
        let pdf = pdf_of_pages(1, |_| None, &drawing);
        assert!(pdf.len() > 2_000_000, "{} bytes", pdf.len());
        let (fit, written, ran) = fit_in_files(&pdf, 1_000_000, Quality::Balanced, false, None);
        let none = PdfFit {
            outcome: FitOutcome::DoesNotFit,
            size: None,
        };
        assert_eq!(fit.unwrap(), none);
        assert!(written.is_empty());
        assert_eq!(ran.len(), fit_ladder(Quality::Balanced).len());
    }

    /// A PDF already under the limit that no step makes smaller stays as it is.
    #[test]
    fn a_pdf_under_the_limit_that_no_step_shrinks_stays_as_it_is() {
        let pdf = pdf_of_pages(1, |_| None, b"");
        let (fit, written, _) = fit_in_files(&pdf, 1_000_000, Quality::Balanced, false, None);
        assert_eq!(fit.unwrap().outcome, FitOutcome::UnderLimit);
        assert!(written.is_empty());
    }

    /// A cancel stops the ladder between steps: no step after it runs, and nothing is written.
    /// One before the first step runs none.
    #[test]
    fn a_cancel_stops_the_fit_between_steps() {
        let pdf = pdf_with(None);
        let (fit, written, ran) = fit_in_files(&pdf, 1, Quality::Balanced, false, Some(0));
        assert_eq!(fit.unwrap().outcome, FitOutcome::Cancelled);
        assert!(written.is_empty());
        assert_eq!(ran, [0]);

        let (fit, written, ran) = fit_in_files(&pdf, 1, Quality::Balanced, false, Some(usize::MAX));
        assert_eq!(fit.unwrap().outcome, FitOutcome::Cancelled);
        assert!(written.is_empty());
        assert!(ran.is_empty());
    }

    /// A signed PDF does not fit, as it does not shrink (#135), unless the run shrank it
    /// anyway: then it fits as any PDF does.
    #[test]
    fn a_signed_pdf_fits_only_when_it_was_shrunk_anyway() {
        let pdf = pdf_with_object(None, Some(SIGNATURE));
        let (fit, written, ran) = fit_in_files(&pdf, 1_000_000, Quality::Balanced, false, None);
        assert_eq!(fit.unwrap().outcome, FitOutcome::DoesNotFit);
        assert!(written.is_empty());
        assert!(ran.is_empty());

        let (fit, written, _) = fit_in_files(&pdf, 1_000_000, Quality::Balanced, true, None);
        let fit = fit.unwrap();
        assert_eq!(fit.outcome, FitOutcome::Fitted { downscaled: false });
        assert_eq!(fit.size, Some(written.len() as u64));
    }
}
