//! Sound files (#139): the tags and cover art of a WAV, AIFF or FLAC file, and MP3 encoding with
//! LAME. The decoder helper decodes the sound itself with AVFoundation and hands the samples to
//! [`Mp3Encoder`], or encodes AAC with AVFoundation; this module reads the tags the output keeps
//! and writes an MP3's ID3v2 tag.
//!
//! The input is untrusted. [`read_audio`] walks the container's chunks or blocks only
//! within their stated sizes and refuses a file whose chunks or blocks are cut short, before
//! AVFoundation reads it.

use std::ffi::{c_float, c_int, c_uchar, c_void};
use std::sync::Mutex;

use crate::{EngineError, MetadataPolicy, Quality};

/// The tags a shrunk sound keeps (#139). Title, artist, album, track number and cover art always
/// stay; `date`, `genre` and `comment` only when the policy keeps other metadata, and `location`
/// only when it keeps the location.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct AudioTags {
    pub title: Option<String>,
    pub artist: Option<String>,
    pub album: Option<String>,
    /// As the file has it, such as "3" or "3/12".
    pub track: Option<String>,
    pub date: Option<String>,
    pub genre: Option<String>,
    pub comment: Option<String>,
    /// Where the sound was recorded: a Vorbis comment LOCATION, or an ID3 TXXX frame named
    /// LOCATION.
    pub location: Option<String>,
    /// The embedded cover art: a JPEG or a PNG. Cover art in another format is left out.
    pub cover: Option<Vec<u8>>,
}

impl AudioTags {
    /// The tags `policy` keeps.
    fn kept_by(mut self, policy: MetadataPolicy) -> Self {
        if !policy.keep_other {
            (self.date, self.genre, self.comment) = (None, None, None);
        }
        if policy.remove_location {
            self.location = None;
        }
        self
    }

    /// Sets each tag that is not set yet from `other`.
    fn fill_from(&mut self, other: AudioTags) {
        let pairs = [
            (&mut self.title, other.title),
            (&mut self.artist, other.artist),
            (&mut self.album, other.album),
            (&mut self.track, other.track),
            (&mut self.date, other.date),
            (&mut self.genre, other.genre),
            (&mut self.comment, other.comment),
            (&mut self.location, other.location),
        ];
        for (field, value) in pairs {
            if field.is_none() {
                *field = value;
            }
        }
        if self.cover.is_none() {
            self.cover = other.cover;
        }
    }
}

fn invalid(reason: impl Into<String>) -> EngineError {
    EngineError::InvalidAudio {
        reason: reason.into(),
    }
}

/// What the engine reads of a sound file before it is decoded (#139).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AudioFile {
    /// The tags and cover art the policy keeps.
    pub tags: AudioTags,
    /// How many sample frames the file says it holds: a PCM WAV's data chunk size over its block
    /// size, an AIFF's frame count, or a FLAC's total samples. None when the file does not say: a
    /// compressed WAV, or a FLAC whose count is 0. The decoder must get exactly this many, or
    /// the sound's data is cut short.
    pub frames: Option<u64>,
}

/// Reads the tags and cover art of a WAV, AIFF or FLAC file that `policy` keeps, and how many
/// frames it holds, and checks that its chunks (WAV, AIFF) or metadata blocks (FLAC) are not cut
/// short and that it has its format and sound data: a WAV's `fmt ` and `data` chunks, an AIFF's
/// `COMM` and `SSND` chunks, a FLAC's STREAMINFO block and at least one byte of frames after its
/// blocks. Anything else is an error.
#[uniffi::export]
pub fn read_audio(input: Vec<u8>, policy: MetadataPolicy) -> Result<AudioFile, EngineError> {
    let (tags, frames) = if input.len() >= 12 && &input[..4] == b"RIFF" && &input[8..12] == b"WAVE"
    {
        riff_tags(&input)?
    } else if input.len() >= 12
        && &input[..4] == b"FORM"
        && (&input[8..12] == b"AIFF" || &input[8..12] == b"AIFC")
    {
        aiff_tags(&input)?
    } else if input.starts_with(b"fLaC") {
        flac_tags(&input)?
    } else {
        return Err(EngineError::UnsupportedFormat);
    };
    Ok(AudioFile {
        tags: tags.kept_by(policy),
        frames,
    })
}

/// A chunk of a RIFF or IFF file: its id and its body.
type Chunk<'a> = ([u8; 4], &'a [u8]);

/// The chunks of a RIFF (little-endian sizes) or IFF (big-endian sizes) file after its 12-byte
/// header, each as its id and body. A chunk with an odd size is followed by a pad byte. Fails
/// when a chunk is cut short, or, for an IFF, when the outer size does not cover them.
///
/// A RIFF (WAV) is read as recording and streaming tools write it: they write the sizes before
/// they know them, and may not fix them. Its outer size counts up to the end of the file when it
/// is larger, 0 or 0xFFFFFFFF; a `data` chunk whose size is 0 or 0xFFFFFFFF runs to the end of
/// the file; and the last chunk may have an odd size and no pad byte. Any other chunk that runs
/// past the end is still cut short. A file over 4 GB (RF64) is not read.
fn chunks(input: &[u8], big_endian: bool) -> Result<Vec<Chunk<'_>>, EngineError> {
    let read = |bytes: &[u8]| {
        let bytes: [u8; 4] = bytes.try_into().expect("4 bytes");
        if big_endian {
            u32::from_be_bytes(bytes)
        } else {
            u32::from_le_bytes(bytes)
        }
    };
    let declared = read(&input[4..8]) as usize;
    let end = match declared.checked_add(8).filter(|&end| end <= input.len()) {
        Some(end) if big_endian || declared != 0 => end,
        _ if !big_endian => input.len(),
        _ => return Err(invalid("the file is cut short")),
    };
    let mut found = Vec::new();
    let mut at = 12;
    while at < end {
        if end - at < 8 {
            return Err(invalid("a chunk header is cut short"));
        }
        let id: [u8; 4] = input[at..at + 4].try_into().expect("4 bytes");
        let size = read(&input[at + 4..at + 8]);
        let body = at + 8;
        if !big_endian && &id == b"data" && (size == 0 || size == u32::MAX) {
            found.push((id, &input[body..]));
            break;
        }
        let size = size as usize;
        let body_end = body
            .checked_add(size)
            .filter(|&body_end| body_end <= end)
            .ok_or_else(|| invalid("a chunk is cut short"))?;
        found.push((id, &input[body..body_end]));
        at = body_end + (size & 1);
    }
    Ok(found)
}

/// A body of chunks with the id `id`, the first.
fn chunk<'a>(chunks: &[Chunk<'a>], id: &[u8; 4]) -> Option<&'a [u8]> {
    chunks
        .iter()
        .find(|(found, _)| found == id)
        .map(|&(_, body)| body)
}

/// The tags of a WAV, and its frame count when it is PCM: format 1 (integer), 3 (float) or
/// 0xFFFE (extensible).
fn riff_tags(input: &[u8]) -> Result<(AudioTags, Option<u64>), EngineError> {
    let chunks = chunks(input, false)?;
    for required in [b"fmt ", b"data"] {
        if !chunks.iter().any(|(id, _)| id == required) {
            let name = String::from_utf8_lossy(required).trim().to_string();
            return Err(invalid(format!("the WAV file has no {name} chunk")));
        }
    }
    let mut tags = AudioTags::default();
    for (id, body) in &chunks {
        match id {
            b"LIST" if body.starts_with(b"INFO") => {
                let mut at = 4;
                while at + 8 <= body.len() {
                    let field = &body[at..at + 4];
                    let size =
                        u32::from_le_bytes(body[at + 4..at + 8].try_into().expect("4")) as usize;
                    let start = at + 8;
                    let Some(stop) = start.checked_add(size).filter(|&stop| stop <= body.len())
                    else {
                        return Err(invalid("an INFO field is cut short"));
                    };
                    let value = latin1_or_utf8(&body[start..stop]);
                    let slot = match field {
                        b"INAM" => &mut tags.title,
                        b"IART" => &mut tags.artist,
                        b"IPRD" => &mut tags.album,
                        b"IPRT" | b"ITRK" => &mut tags.track,
                        b"ICRD" => &mut tags.date,
                        b"IGNR" => &mut tags.genre,
                        b"ICMT" => &mut tags.comment,
                        _ => &mut None,
                    };
                    if slot.is_none() {
                        *slot = value;
                    }
                    at = stop + (size & 1);
                }
            }
            b"id3 " | b"ID3 " => tags.fill_from(id3_tags(body)),
            _ => {}
        }
    }
    let format = chunk(&chunks, b"fmt ").unwrap_or_default();
    let data = chunk(&chunks, b"data").unwrap_or_default();
    let frames = match format {
        [tag0, tag1, _, _, _, _, _, _, _, _, _, _, block0, block1, ..] => {
            let (tag, block) = (
                u16::from_le_bytes([*tag0, *tag1]),
                u16::from_le_bytes([*block0, *block1]),
            );
            ([1, 3, 0xFFFE].contains(&tag) && block > 0)
                .then(|| data.len() as u64 / u64::from(block))
        }
        _ => return Err(invalid("the WAV format chunk is too short")),
    };
    Ok((tags, frames))
}

/// The tags of an AIFF and its frame count, from its COMM chunk.
fn aiff_tags(input: &[u8]) -> Result<(AudioTags, Option<u64>), EngineError> {
    let chunks = chunks(input, true)?;
    for required in [b"COMM", b"SSND"] {
        if !chunks.iter().any(|(id, _)| id == required) {
            let name = String::from_utf8_lossy(required).to_string();
            return Err(invalid(format!("the AIFF file has no {name} chunk")));
        }
    }
    let mut tags = AudioTags::default();
    for (id, body) in &chunks {
        if id == b"ID3 " || id == b"id3 " {
            tags.fill_from(id3_tags(body));
        }
    }
    // The AIFF text chunks count only where the ID3 tag has no such tag.
    let mut text = AudioTags::default();
    for (id, body) in &chunks {
        let slot = match id {
            b"NAME" => &mut text.title,
            b"AUTH" => &mut text.artist,
            b"ANNO" => &mut text.comment,
            _ => continue,
        };
        if slot.is_none() {
            *slot = latin1_or_utf8(body);
        }
    }
    tags.fill_from(text);
    let frames = match chunk(&chunks, b"COMM").unwrap_or_default() {
        [_, _, a, b, c, d, ..] => u32::from_be_bytes([*a, *b, *c, *d]),
        _ => return Err(invalid("the AIFF COMM chunk is too short")),
    };
    Ok((tags, Some(u64::from(frames))))
}

/// The tags of a FLAC, and its total samples from STREAMINFO unless that is 0 (unknown).
fn flac_tags(input: &[u8]) -> Result<(AudioTags, Option<u64>), EngineError> {
    let mut tags = AudioTags::default();
    let mut frames = None;
    let mut covers: Vec<(u32, Vec<u8>)> = Vec::new();
    let mut at = 4;
    let mut first = true;
    loop {
        if input.len() - at < 4 {
            return Err(invalid("a FLAC metadata block header is cut short"));
        }
        let header = input[at];
        let (last, kind) = (header & 0x80 != 0, header & 0x7F);
        let size = u32::from_be_bytes([0, input[at + 1], input[at + 2], input[at + 3]]) as usize;
        let body = at + 4;
        if input.len() - body < size {
            return Err(invalid("a FLAC metadata block is cut short"));
        }
        let block = &input[body..body + size];
        if first && (kind != 0 || size != 34) {
            return Err(invalid(
                "the FLAC file does not start with its STREAMINFO block",
            ));
        }
        if first {
            // 36 bits of total samples, after the 4 bits of bits per sample at byte 13.
            let total = block[13..18]
                .iter()
                .fold(0u64, |total, &byte| (total << 8) | u64::from(byte))
                & 0xF_FFFF_FFFF;
            frames = (total > 0).then_some(total);
        }
        first = false;
        match kind {
            4 => vorbis_comments(block, &mut tags)?,
            6 => {
                if let Some(cover) = flac_picture(block)? {
                    covers.push(cover);
                }
            }
            _ => {}
        }
        at = body + size;
        if last {
            break;
        }
    }
    if at >= input.len() {
        return Err(invalid("the FLAC file has no audio frames"));
    }
    // The front cover (picture type 3) first, else the first picture.
    let front = covers.iter().position(|(kind, _)| *kind == 3).unwrap_or(0);
    if !covers.is_empty() {
        tags.cover = Some(covers.swap_remove(front).1);
    }
    Ok((tags, frames))
}

/// A little-endian u32 at `at` in `block`, and the offset after it.
fn le_u32(block: &[u8], at: usize) -> Result<(usize, usize), EngineError> {
    let bytes = block
        .get(at..at + 4)
        .ok_or_else(|| invalid("a FLAC comment is cut short"))?;
    Ok((
        u32::from_le_bytes(bytes.try_into().expect("4")) as usize,
        at + 4,
    ))
}

/// A FLAC VORBIS_COMMENT block (little-endian lengths): the vendor string, then KEY=value
/// comments.
fn vorbis_comments(block: &[u8], tags: &mut AudioTags) -> Result<(), EngineError> {
    let (vendor, at) = le_u32(block, 0)?;
    let at = at
        .checked_add(vendor)
        .filter(|&at| at <= block.len())
        .ok_or_else(|| invalid("a FLAC comment is cut short"))?;
    let (count, mut at) = le_u32(block, at)?;
    for _ in 0..count {
        let (size, start) = le_u32(block, at)?;
        let stop = start
            .checked_add(size)
            .filter(|&stop| stop <= block.len())
            .ok_or_else(|| invalid("a FLAC comment is cut short"))?;
        let comment = String::from_utf8_lossy(&block[start..stop]);
        if let Some((key, value)) = comment.split_once('=') {
            let slot = match key.to_ascii_uppercase().as_str() {
                "TITLE" => &mut tags.title,
                "ARTIST" => &mut tags.artist,
                "ALBUM" => &mut tags.album,
                "TRACKNUMBER" => &mut tags.track,
                "DATE" => &mut tags.date,
                "GENRE" => &mut tags.genre,
                "COMMENT" | "DESCRIPTION" => &mut tags.comment,
                "LOCATION" => &mut tags.location,
                _ => &mut None,
            };
            if slot.is_none() && !value.is_empty() {
                *slot = Some(value.to_string());
            }
        }
        at = stop;
    }
    Ok(())
}

/// A FLAC PICTURE block (big-endian lengths): its picture type and image, when the image is a
/// JPEG or a PNG.
fn flac_picture(block: &[u8]) -> Result<Option<(u32, Vec<u8>)>, EngineError> {
    let short = || invalid("a FLAC picture is cut short");
    let be = |at: usize| -> Result<usize, EngineError> {
        let bytes = block.get(at..at + 4).ok_or_else(short)?;
        Ok(u32::from_be_bytes(bytes.try_into().expect("4")) as usize)
    };
    let kind = be(0)? as u32;
    let mime = be(4)?;
    let at = 8usize.checked_add(mime).ok_or_else(short)?;
    let description = be(at)?;
    // The description, then width, height, depth and colors.
    let at = (at + 4).checked_add(description).ok_or_else(short)? + 16;
    let size = be(at)?;
    let start = at + 4;
    let image = start
        .checked_add(size)
        .and_then(|stop| block.get(start..stop))
        .ok_or_else(short)?;
    Ok(is_cover_image(image).then(|| (kind, image.to_vec())))
}

fn is_cover_image(image: &[u8]) -> bool {
    image.starts_with(crate::PNG_SIGNATURE) || image.starts_with(crate::jpeg::JPEG_SIGNATURE)
}

/// Text that is UTF-8, or else Latin-1 as RIFF INFO and AIFF text chunks often are, without its
/// trailing NULs and spaces. None when nothing is left.
fn latin1_or_utf8(bytes: &[u8]) -> Option<String> {
    let text = match std::str::from_utf8(bytes) {
        Ok(text) => text.to_string(),
        Err(_) => bytes.iter().map(|&byte| byte as char).collect(),
    };
    let text = text.trim_end_matches(['\0', ' ']).to_string();
    (!text.is_empty()).then_some(text)
}

/// The tags of an ID3v2.3 or ID3v2.4 tag. An ID3v2.2 tag, a tag that is cut short, or one with
/// unsynchronisation gives no tags: it is not a reason to refuse the file.
fn id3_tags(tag: &[u8]) -> AudioTags {
    let mut tags = AudioTags::default();
    if tag.len() < 10 || &tag[..3] != b"ID3" {
        return tags;
    }
    let (version, flags) = (tag[3], tag[5]);
    if !(3..=4).contains(&version) || flags & 0x80 != 0 {
        return tags;
    }
    let size = syncsafe(&tag[6..10]);
    let Some(body) = tag.get(10..10 + size) else {
        return tags;
    };
    let mut at = 0;
    if flags & 0x40 != 0 {
        // An extended header: skip it.
        let Some(bytes) = body.get(..4) else {
            return tags;
        };
        let size = if version == 4 {
            syncsafe(bytes)
        } else {
            u32::from_be_bytes(bytes.try_into().expect("4")) as usize + 4
        };
        at = size;
    }
    while at + 10 <= body.len() && body[at] != 0 {
        let id = &body[at..at + 4];
        let size = if version == 4 {
            syncsafe(&body[at + 4..at + 8])
        } else {
            u32::from_be_bytes(body[at + 4..at + 8].try_into().expect("4")) as usize
        };
        let start = at + 10;
        let Some(frame) = start
            .checked_add(size)
            .and_then(|stop| body.get(start..stop))
        else {
            break;
        };
        // A compressed, encrypted or unsynchronised frame is left out.
        let format_flags = body[at + 9];
        let skip = if version == 4 {
            format_flags & 0x0F != 0
        } else {
            format_flags & 0xC0 != 0
        };
        if !skip {
            id3_frame(id, frame, &mut tags);
        }
        at = start + size;
    }
    tags
}

fn syncsafe(bytes: &[u8]) -> usize {
    bytes
        .iter()
        .fold(0usize, |size, &byte| (size << 7) | usize::from(byte & 0x7F))
}

fn id3_frame(id: &[u8], frame: &[u8], tags: &mut AudioTags) {
    let slot = match id {
        b"TIT2" => &mut tags.title,
        b"TPE1" => &mut tags.artist,
        b"TALB" => &mut tags.album,
        b"TRCK" => &mut tags.track,
        b"TDRC" | b"TYER" => &mut tags.date,
        b"TCON" => &mut tags.genre,
        b"COMM" => {
            // Encoding, language, a description, then the text.
            if let Some((&encoding, rest)) = frame.split_first()
                && let Some(rest) = rest.get(3..)
                && let Some((_, text)) = split_text(encoding, rest)
                && tags.comment.is_none()
            {
                tags.comment = id3_text(encoding, text);
            }
            return;
        }
        b"TXXX" => {
            if let Some((&encoding, rest)) = frame.split_first()
                && let Some((description, value)) = split_text(encoding, rest)
                && id3_text(encoding, description)
                    .is_some_and(|d| d.eq_ignore_ascii_case("LOCATION"))
                && tags.location.is_none()
            {
                tags.location = id3_text(encoding, value);
            }
            return;
        }
        b"APIC" => {
            // Encoding, MIME type, picture type, description, then the image.
            if let Some((&encoding, rest)) = frame.split_first()
                && let Some(nul) = rest.iter().position(|&byte| byte == 0)
                && let Some((&kind, rest)) = rest[nul + 1..].split_first()
                && let Some((_, image)) = split_text(encoding, rest)
                && is_cover_image(image)
                && (tags.cover.is_none() || kind == 3)
            {
                tags.cover = Some(image.to_vec());
            }
            return;
        }
        _ => return,
    };
    if slot.is_none()
        && let Some((&encoding, text)) = frame.split_first()
    {
        *slot = id3_text(encoding, text);
    }
}

/// Splits ID3 text in `encoding` at its first terminator: one NUL byte, or two for UTF-16 on a
/// two-byte boundary.
fn split_text(encoding: u8, bytes: &[u8]) -> Option<(&[u8], &[u8])> {
    if encoding == 1 || encoding == 2 {
        let at = (0..bytes.len() / 2).find(|&i| bytes[2 * i] == 0 && bytes[2 * i + 1] == 0)?;
        Some((&bytes[..2 * at], &bytes[2 * at + 2..]))
    } else {
        let at = bytes.iter().position(|&byte| byte == 0)?;
        Some((&bytes[..at], &bytes[at + 1..]))
    }
}

/// ID3 text in `encoding`: 0 Latin-1, 1 UTF-16 with a byte order mark, 2 UTF-16BE, 3 UTF-8. Only
/// the first of several values (separated by NULs) counts.
fn id3_text(encoding: u8, bytes: &[u8]) -> Option<String> {
    let text = match encoding {
        0 => bytes.iter().map(|&byte| byte as char).collect(),
        1 | 2 => {
            let (little, bytes) = match bytes {
                [0xFF, 0xFE, rest @ ..] => (true, rest),
                [0xFE, 0xFF, rest @ ..] => (false, rest),
                _ => (false, bytes),
            };
            let units = bytes.as_chunks::<2>().0.iter().map(|&pair| {
                if little {
                    u16::from_le_bytes(pair)
                } else {
                    u16::from_be_bytes(pair)
                }
            });
            char::decode_utf16(units)
                .map(|c| c.unwrap_or(char::REPLACEMENT_CHARACTER))
                .collect()
        }
        3 => String::from_utf8_lossy(bytes).into_owned(),
        _ => return None,
    };
    let text: String = text.split('\0').next().unwrap_or("").trim_end().to_string();
    (!text.is_empty()).then_some(text)
}

/// An ID3v2.4 tag with `tags`, in UTF-8, for the start of an MP3. Empty when there is no tag.
fn id3v2_tag(tags: &AudioTags) -> Vec<u8> {
    fn frame(out: &mut Vec<u8>, id: &[u8; 4], body: &[u8]) {
        out.extend_from_slice(id);
        out.extend_from_slice(&to_syncsafe(body.len()));
        out.extend_from_slice(&[0, 0]);
        out.extend_from_slice(body);
    }
    let mut frames = Vec::new();
    let texts = [
        (b"TIT2", &tags.title),
        (b"TPE1", &tags.artist),
        (b"TALB", &tags.album),
        (b"TRCK", &tags.track),
        (b"TDRC", &tags.date),
        (b"TCON", &tags.genre),
    ];
    for (id, value) in texts {
        if let Some(value) = value {
            frame(&mut frames, id, &[&[3], value.as_bytes()].concat());
        }
    }
    if let Some(comment) = &tags.comment {
        frame(
            &mut frames,
            b"COMM",
            &[&[3], &b"und\0"[..], comment.as_bytes()].concat(),
        );
    }
    if let Some(location) = &tags.location {
        frame(
            &mut frames,
            b"TXXX",
            &[&[3], &b"LOCATION\0"[..], location.as_bytes()].concat(),
        );
    }
    if let Some(cover) = &tags.cover {
        let mime: &[u8] = if cover.starts_with(crate::PNG_SIGNATURE) {
            b"image/png\0"
        } else {
            b"image/jpeg\0"
        };
        // Front cover (3), an empty description.
        frame(&mut frames, b"APIC", &[&[3], mime, &[3, 0], cover].concat());
    }
    if frames.is_empty() {
        return frames;
    }
    let mut tag = b"ID3\x04\x00\x00".to_vec();
    tag.extend_from_slice(&to_syncsafe(frames.len()));
    tag.extend_from_slice(&frames);
    tag
}

fn to_syncsafe(size: usize) -> [u8; 4] {
    [21, 14, 7, 0].map(|shift| ((size >> shift) & 0x7F) as u8)
}

// libmp3lame (engine/third_party/lame, built by build.rs). Only what the encoder calls.
#[allow(non_camel_case_types)]
type lame_t = *mut c_void;
unsafe extern "C" {
    fn lame_init() -> lame_t;
    fn lame_close(gfp: lame_t) -> c_int;
    fn lame_set_num_channels(gfp: lame_t, channels: c_int) -> c_int;
    fn lame_set_in_samplerate(gfp: lame_t, rate: c_int) -> c_int;
    fn lame_set_VBR(gfp: lame_t, mode: c_int) -> c_int;
    fn lame_set_VBR_quality(gfp: lame_t, quality: c_float) -> c_int;
    fn lame_set_bWriteVbrTag(gfp: lame_t, write: c_int) -> c_int;
    fn lame_set_write_id3tag_automatic(gfp: lame_t, automatic: c_int);
    fn lame_init_params(gfp: lame_t) -> c_int;
    fn lame_encode_buffer_ieee_float(
        gfp: lame_t,
        left: *const c_float,
        right: *const c_float,
        samples: c_int,
        out: *mut c_uchar,
        size: c_int,
    ) -> c_int;
    fn lame_encode_buffer_interleaved_ieee_float(
        gfp: lame_t,
        pcm: *const c_float,
        samples: c_int,
        out: *mut c_uchar,
        size: c_int,
    ) -> c_int;
    fn lame_encode_flush(gfp: lame_t, out: *mut c_uchar, size: c_int) -> c_int;
    fn lame_get_lametag_frame(gfp: lame_t, out: *mut c_uchar, size: usize) -> usize;
}

/// LAME's `vbr_mtrh`, its recommended VBR mode.
const VBR_MTRH: c_int = 4;
/// The most frames one [`Mp3Encoder::encode`] call takes: LAME counts them, and the bytes of
/// its output, in a C int.
const MAX_FRAMES_PER_CALL: usize = 1 << 28;

/// One MP3 encode with LAME, in VBR (#139): V2 (about 190 kbps) at Balanced, V5 (about 130 kbps)
/// at Smallest. The helper feeds it the decoded samples in chunks, then [`Mp3Encoder::finish`]
/// gives the MP3 with an ID3v2.4 tag in front, and LAME's Info tag frame, which holds the
/// encoder delay and padding so players show and play the exact duration.
#[derive(uniffi::Object)]
pub struct Mp3Encoder {
    state: Mutex<Option<Lame>>,
}

struct Lame {
    gfp: lame_t,
    channels: u8,
    mp3: Vec<u8>,
}

// The LAME instance is only used under the Mutex.
unsafe impl Send for Lame {}

impl Drop for Lame {
    fn drop(&mut self) {
        // SAFETY: gfp came from lame_init and is closed once, here.
        unsafe { lame_close(self.gfp) };
    }
}

#[uniffi::export]
impl Mp3Encoder {
    /// An encoder for `channels` (1 or 2) channels at `sample_rate` Hz, at `quality` (Balanced
    /// or Smallest; an MP3 is never lossless). LAME picks the output sample rate: the input's,
    /// or the nearest MP3 rate below it.
    #[uniffi::constructor]
    pub fn new(channels: u8, sample_rate: u32, quality: Quality) -> Result<Self, EngineError> {
        let vbr = match quality {
            Quality::Balanced => 2.0,
            Quality::Smallest => 5.0,
            Quality::Lossless | Quality::Target { .. } => {
                return Err(EngineError::CannotConvert {
                    reason: "an MP3 is made at Balanced or Smallest only".into(),
                });
            }
        };
        if !(1..=2).contains(&channels) {
            return Err(invalid("an MP3 has 1 or 2 channels"));
        }
        let rate =
            c_int::try_from(sample_rate).map_err(|_| invalid("the sample rate is too high"))?;
        // SAFETY: lame_init returns a new instance or null; every call below takes it.
        let gfp = unsafe { lame_init() };
        if gfp.is_null() {
            return Err(invalid("LAME could not start"));
        }
        let lame = Lame {
            gfp,
            channels,
            mp3: Vec::new(),
        };
        // SAFETY: gfp is a live instance, set up before lame_init_params as LAME requires.
        let status = unsafe {
            lame_set_num_channels(gfp, c_int::from(channels));
            lame_set_in_samplerate(gfp, rate);
            lame_set_VBR(gfp, VBR_MTRH);
            lame_set_VBR_quality(gfp, vbr);
            lame_set_bWriteVbrTag(gfp, 1);
            lame_set_write_id3tag_automatic(gfp, 0);
            lame_init_params(gfp)
        };
        if status < 0 {
            return Err(invalid(format!(
                "LAME cannot encode {channels} channels at {sample_rate} Hz"
            )));
        }
        Ok(Self {
            state: Mutex::new(Some(lame)),
        })
    }

    /// Encodes `samples`: 32-bit float samples, full scale ±1, interleaved when there are two
    /// channels, in chunks of at most 2^28 frames.
    pub fn encode(&self, samples: Vec<f32>) -> Result<(), EngineError> {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let lame = state
            .as_mut()
            .ok_or_else(|| invalid("the MP3 is finished"))?;
        let channels = usize::from(lame.channels);
        let frames = samples.len() / channels;
        if !samples.len().is_multiple_of(channels) || frames > MAX_FRAMES_PER_CALL {
            return Err(invalid(
                "the samples are not whole frames, or too many at once",
            ));
        }
        if frames == 0 {
            return Ok(());
        }
        // LAME's own bound is 1.25 bytes per frame plus 7200, more when it raises the sample rate.
        let mut out = vec![0u8; 2 * frames + 7200];
        // SAFETY: the pointers cover `frames` frames of input and `out.len()` bytes of output.
        let written = unsafe {
            if channels == 1 {
                lame_encode_buffer_ieee_float(
                    lame.gfp,
                    samples.as_ptr(),
                    samples.as_ptr(),
                    frames as c_int,
                    out.as_mut_ptr(),
                    out.len() as c_int,
                )
            } else {
                lame_encode_buffer_interleaved_ieee_float(
                    lame.gfp,
                    samples.as_ptr(),
                    frames as c_int,
                    out.as_mut_ptr(),
                    out.len() as c_int,
                )
            }
        };
        let written = usize::try_from(written)
            .map_err(|_| invalid(format!("LAME failed to encode ({written})")))?;
        lame.mp3.extend_from_slice(&out[..written]);
        Ok(())
    }

    /// Ends the encode and returns the MP3: an ID3v2.4 tag with `tags` (none when they are all
    /// empty), then the MP3 frames, the first of them LAME's Info tag frame.
    pub fn finish(&self, tags: AudioTags) -> Result<Vec<u8>, EngineError> {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let mut lame = state.take().ok_or_else(|| invalid("the MP3 is finished"))?;
        let mut out = vec![0u8; 7200];
        // SAFETY: out holds 7200 bytes, the size LAME's flush asks for.
        let written = unsafe { lame_encode_flush(lame.gfp, out.as_mut_ptr(), out.len() as c_int) };
        let written = usize::try_from(written)
            .map_err(|_| invalid(format!("LAME failed to finish ({written})")))?;
        lame.mp3.extend_from_slice(&out[..written]);
        // The Info tag frame replaces the empty frame LAME wrote first.
        let mut frame = vec![0u8; 2880];
        // SAFETY: frame holds frame.len() bytes.
        let size = unsafe { lame_get_lametag_frame(lame.gfp, frame.as_mut_ptr(), frame.len()) };
        if size > 0 && size <= frame.len() && size <= lame.mp3.len() {
            lame.mp3[..size].copy_from_slice(&frame[..size]);
        }
        let mut mp3 = id3v2_tag(&tags);
        mp3.append(&mut lame.mp3);
        Ok(mp3)
    }
}

/// For the fuzz target and the corpus replay (#139): [`read_audio`] on `data` behind a WAV, AIFF
/// or FLAC signature (the one it has, else one picked by its length) under both metadata
/// settings, then the MP3 encoder at both presets on `data` read as float samples, one or two
/// channels at a sample rate picked by its first byte, with the tags read when there were any.
#[doc(hidden)]
pub fn fuzz_audio(data: &[u8]) {
    let signed = [b"RIFF", b"FORM", b"fLaC"]
        .iter()
        .any(|signature| data.starts_with(*signature));
    let input = if signed {
        data.to_vec()
    } else {
        let header: &[u8] = match data.len() % 3 {
            0 => b"RIFF\0\0\0\0WAVE",
            1 => b"FORM\0\0\0\0AIFF",
            _ => b"fLaC",
        };
        [header, data].concat()
    };
    let mut tags = AudioTags::default();
    for (remove_location, keep_other) in [(true, false), (false, true)] {
        let policy = MetadataPolicy {
            remove_location,
            keep_other,
        };
        if let Ok(file) = read_audio(input.clone(), policy) {
            tags = file.tags;
        }
    }
    let channels = 1 + data.len() as u8 % 2;
    let rate = [8_000, 11_025, 22_050, 32_000, 44_100, 48_000, 96_000]
        [usize::from(data.first().copied().unwrap_or(0) % 7)];
    let samples: Vec<f32> = data
        .as_chunks::<4>()
        .0
        .iter()
        .map(|&bytes| f32::from_le_bytes(bytes))
        .collect();
    let whole = samples.len() - samples.len() % usize::from(channels);
    for quality in [Quality::Balanced, Quality::Smallest] {
        if let Ok(encoder) = Mp3Encoder::new(channels, rate, quality) {
            let _ = encoder.encode(samples[..whole].to_vec());
            let _ = encoder.finish(tags.clone());
        }
    }
}
