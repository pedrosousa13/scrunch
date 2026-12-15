//! Metadata (#10): which of the input's metadata the output keeps, by [`MetadataPolicy`], and
//! which inputs are HDR.
//!
//! Stripping edits the container only: it drops or rewrites JPEG segments and PNG chunks and
//! copies the image data as it is, so the pixels do not change. Every input is untrusted: every
//! offset and length is checked, and what cannot be read is treated as metadata to remove,
//! unless the policy keeps everything. When the policy removes something and the file cannot be
//! edited, that is an error: the input never goes out with the metadata still in it.

use crate::jpeg::ICC_TAG;
use crate::{EngineError, ImageFormat, MetadataPolicy};

/// Splitting a gain map JPEG into its images and putting it back together (#171). A child
/// module, so it reads JPEG structure with this module's walk.
#[path = "gain_map_jpeg.rs"]
pub(crate) mod gain_map_jpeg;

/// APP1 segments with EXIF start with this.
pub(crate) const EXIF_TAG: &[u8] = b"Exif\0\0";
/// APP1 segments with an XMP packet start with this.
const XMP_TAG: &[u8] = b"http://ns.adobe.com/xap/1.0/\0";
/// APP1 segments with a part of a long XMP packet (ExtendedXMP) start with this. Between the
/// tag and the part come the packet's GUID (32 bytes), then its full length and the part's
/// offset in it (4 bytes each).
const XMP_EXTENSION_TAG: &[u8] = b"http://ns.adobe.com/xmp/extension/\0";
/// The length of the GUID, where the part's offset is, and the length of the whole header.
const XMP_EXTENSION_GUID: usize = 32;
const XMP_EXTENSION_OFFSET_AT: usize = XMP_EXTENSION_GUID + 4;
const XMP_EXTENSION_HEADER: usize = XMP_EXTENSION_OFFSET_AT + 4;
/// APP13 segments with Photoshop image resources start with this.
const PHOTOSHOP_TAG: &[u8] = b"Photoshop 3.0\0";
/// Photoshop image resources that may hold a location: EXIF and XMP.
const PHOTOSHOP_EXIF: u16 = 0x0422;
const PHOTOSHOP_XMP: u16 = 0x0424;
/// APP0 segments with JFIF start with this; then the version, the density and the thumbnail's
/// size, a byte each for its width and height, end the header, and its pixels follow.
const JFIF_TAG: &[u8] = b"JFIF\0";
const JFIF_HEADER: usize = 14;
const JFIF_THUMBNAIL_SIZE: std::ops::Range<usize> = 12..14;
/// APP14 segments with Adobe's color transform start with this.
const ADOBE_TAG: &[u8] = b"Adobe";
/// APP2 segments with a Multi-Picture Format index start with this.
const MPF_TAG: &[u8] = b"MPF\0";

/// APP2 segments with ISO 21496-1 gain map metadata start with this.
const ISO_GAIN_MAP_TAG: &[u8] = b"urn:iso:std:iso:ts:21496:-1\0";
/// The XMP namespace of Adobe's and Android's (Ultra HDR) gain map metadata.
const HDRGM_NAMESPACE: &[u8] = b"http://ns.adobe.com/hdr-gain-map/1.0/";
/// The XMP namespace that marks Apple's gain map image (iOS 14 to 17).
const APPLE_GAIN_MAP_NAMESPACE: &[u8] = b"http://ns.apple.com/HDRGainMap/1.0/";
/// The XMP namespaces that mark gain map metadata.
const GAIN_MAP_NAMESPACES: [&[u8]; 2] = [HDRGM_NAMESPACE, APPLE_GAIN_MAP_NAMESPACE];

/// EXIF types: an unsigned 16-bit number, as the orientation is; an unsigned 32-bit number;
/// and an IFD offset, which pointers to IFDs may have instead of LONG.
const SHORT: u16 = 3;
const LONG: u16 = 4;
const IFD: u16 = 13;

/// EXIF tags the policy looks at.
const ORIENTATION: u16 = 0x0112;
const EXIF_IFD: u16 = 0x8769;
const GPS_IFD: u16 = 0x8825;
const INTEROP_IFD: u16 = 0xA005;
/// Blocks EXIF can carry in its first IFD: XMP and Photoshop resources.
const EXIF_XMP: u16 = 0x02BC;
const EXIF_PHOTOSHOP: u16 = 0x8649;
const THUMBNAIL_OFFSET: u16 = 0x0201;
const THUMBNAIL_LENGTH: u16 = 0x0202;
/// The maker note, in the EXIF IFD: where iOS 14 to 17 put an Apple gain map's headroom.
const MAKER_NOTE: u16 = 0x927C;
/// The tags whose values give an EXIF block its structure, which blanking other metadata in
/// place keeps: the orientation, and the pointers to the other IFDs and the thumbnail.
const EXIF_STRUCTURE: [u16; 6] = [
    ORIENTATION,
    EXIF_IFD,
    GPS_IFD,
    INTEROP_IFD,
    THUMBNAIL_OFFSET,
    THUMBNAIL_LENGTH,
];

/// The TIFF header: the byte order, 42, and the offset of the first IFD.
const TIFF_HEADER: usize = 8;

/// Where an IFD at `at` with `count` entries is: the count, the 12-byte entries and the offset
/// of the next IFD.
fn ifd_span(at: usize, count: usize) -> std::ops::Range<usize> {
    at..at + 2 + 12 * count + 4
}

/// The ancillary PNG chunks that describe the image, not metadata: transparency, color, size
/// and animation. `mDCv` and `cLLi` are the names drafts of the PNG standard gave `mDCV` and
/// `cLLI`.
const PNG_IMAGE_CHUNKS: [&[u8]; 22] = [
    b"tRNS", b"gAMA", b"cHRM", b"sRGB", b"iCCP", b"cICP", b"mDCV", b"cLLI", b"mDCv", b"cLLi",
    b"sBIT", b"bKGD", b"hIST", b"pHYs", b"sPLT", b"acTL", b"fcTL", b"fdAT", b"oFFs", b"pCAL",
    b"sCAL", b"sTER",
];

/// The most a rebuilt EXIF block may hold. A real one with the orientation and the GPS data is
/// well under 1 KB; this refuses blocks whose entries point to the same values many times over.
const MINIMAL_EXIF_MAX: usize = 64 * 1024;

/// What happens to one segment or chunk.
enum Fate {
    Keep,
    Drop,
    Replace(Vec<u8>),
}

/// The input with the metadata the policy removes taken out, the image data untouched; None
/// when the policy removes nothing. An error when the policy would remove something and the
/// file's structure cannot be read: then nothing can be removed safely.
pub(crate) fn strip(
    format: ImageFormat,
    input: &[u8],
    policy: MetadataPolicy,
) -> Result<Option<Vec<u8>>, EngineError> {
    match format {
        ImageFormat::Png => strip_png(input, policy),
        _ => strip_jpeg(input, policy),
    }
}

/// Whether the image is HDR ([`png_is_hdr`], [`jpeg_is_hdr`]).
pub(crate) fn is_hdr(format: ImageFormat, input: &[u8]) -> bool {
    match format {
        ImageFormat::Png => png_is_hdr(input),
        _ => jpeg_is_hdr(input),
    }
}

impl MetadataPolicy {
    /// The policy keeps everything, so there is nothing to remove.
    fn keeps_everything(self) -> bool {
        self.keep_other && !self.remove_location
    }

    /// Whether a block of other metadata stays: when other metadata is kept, unless it may hold
    /// a location and the location goes.
    pub(crate) fn keeps_other(self, may_hold_location: bool) -> bool {
        self.keep_other && !(self.remove_location && may_hold_location)
    }
}

/// Stripping a JPEG: the segments the policy removes go, and so does everything after the
/// primary image's end of image (camera previews, which carry their own metadata).
///
/// With other metadata kept but not the location, what may hold a location goes too: XMP and
/// Photoshop resources with GPS data, comments that mention GPS, and every application segment
/// that is not read (C2PA content credentials in APP11 among them).
///
/// Kept whatever the policy: JFIF (APP0) and Adobe's color transform (APP14), which decoders
/// need, the ICC profile, the tables, frame and scan headers, and the scans. A JFIF thumbnail
/// is other metadata; other data in APP0 or APP14 is not read. The Multi-Picture Format index is
/// always dropped: it gives the file's size and offsets, which no longer hold. HDR JPEGs, whose
/// gain map comes after the primary image, never get here ([`blank_metadata`]).
fn strip_jpeg(input: &[u8], policy: MetadataPolicy) -> Result<Option<Vec<u8>>, EngineError> {
    if policy.keeps_everything() {
        return Ok(None);
    }
    let jpeg = walk_jpeg(input).ok_or_else(|| EngineError::InvalidJpeg {
        reason: "its segments cannot be read to remove metadata".into(),
    })?;
    // A long XMP packet is split over segments, so one GPS property anywhere marks them all,
    // and so does one whose name is split over two parts.
    let xmp_has_location = jpeg.segments().any(|(marker, data)| {
        matches!(Segment::of(marker, data), Segment::Xmp | Segment::XmpPart)
            && contains(data, b"GPS")
    }) || contains(&extended_xmp_parts(jpeg.segments()).concat(), b"GPS");
    let mut output = Vec::with_capacity(input.len());
    for piece in &jpeg.pieces {
        let (marker, data) = match *piece {
            Piece::Raw(raw) => {
                output.extend_from_slice(raw);
                continue;
            }
            Piece::Segment { marker, data } => (marker, data),
        };
        let fate = match Segment::of(marker, data) {
            Segment::Exif => match filter_exif(&data[EXIF_TAG.len()..], policy) {
                Fate::Replace(tiff) => Fate::Replace([EXIF_TAG, &tiff].concat()),
                fate => fate,
            },
            Segment::Xmp | Segment::XmpPart => keep_if(policy.keeps_other(xmp_has_location)),
            Segment::Photoshop => keep_if(policy.keeps_other(
                photoshop_location(data, PHOTOSHOP_TAG.len()).is_none_or(|found| !found.is_empty()),
            )),
            Segment::Jfif if policy.keep_other || data.len() <= JFIF_HEADER => Fate::Keep,
            Segment::Jfif => {
                let mut header = data[..JFIF_HEADER].to_vec();
                header[JFIF_THUMBNAIL_SIZE].fill(0);
                Fate::Replace(header)
            }
            Segment::Adobe | Segment::Icc | Segment::NotMetadata => Fate::Keep,
            Segment::Index => Fate::Drop,
            Segment::Comment => keep_if(policy.keeps_other(contains(data, b"GPS"))),
            Segment::GainMap | Segment::Unread => keep_if(policy.keeps_other(true)),
        };
        let data = match &fate {
            Fate::Keep => data,
            Fate::Drop => continue,
            Fate::Replace(data) => data,
        };
        // A rebuilt EXIF block is no longer than the original unless the file is malformed;
        // one that no longer fits a segment is dropped.
        let Ok(len) = u16::try_from(data.len() + 2) else {
            continue;
        };
        output.extend_from_slice(&[0xFF, marker]);
        output.extend_from_slice(&len.to_be_bytes());
        output.extend_from_slice(data);
    }
    Ok((output != input).then_some(output))
}

/// The segments of the primary image to copy into a re-encode: the application segments and
/// comments, wherever they are. Leaves out JFIF (APP0), which the encoder writes itself, Adobe's
/// color transform (APP14), whose flag would not match the new data, and the Multi-Picture
/// Format index, whose offsets would not hold. Only called on input that was stripped by the
/// policy, so only what the policy keeps is left.
pub(crate) fn jpeg_metadata_segments(input: &[u8]) -> Vec<(u8, Vec<u8>)> {
    let Some(jpeg) = walk_jpeg(input) else {
        return Vec::new();
    };
    jpeg.segments()
        .filter(|&(marker, data)| {
            !matches!(
                Segment::of(marker, data),
                Segment::Jfif | Segment::Adobe | Segment::Index | Segment::NotMetadata
            )
        })
        .map(|(marker, data)| (marker, data.to_vec()))
        .collect()
}

/// The XMP packet of a PNG (an iTXt chunk with the keyword "XML:com.adobe.xmp", inflated when
/// compressed) or of a JPEG (the APP1 XMP segment; the parts of a long packet, ExtendedXMP, are
/// left out), for another format to carry. Only called on input that was stripped by the
/// policy, so it is there only when the policy keeps it.
pub(crate) fn xmp(format: ImageFormat, input: &[u8]) -> Option<Vec<u8>> {
    if format != ImageFormat::Png {
        let jpeg = walk_jpeg(input)?;
        return jpeg.segments().find_map(|(marker, data)| {
            matches!(Segment::of(marker, data), Segment::Xmp)
                .then(|| data[XMP_TAG.len()..].to_vec())
        });
    }
    const KEYWORD: &[u8] = b"XML:com.adobe.xmp\0";
    png_chunks(input)?.into_iter().find_map(|chunk| {
        let rest = (chunk.name == b"iTXt")
            .then(|| chunk.data.strip_prefix(KEYWORD))
            .flatten()?;
        // The compression flag and method, then the language and the translated keyword, each
        // ending in NUL, then the text.
        let (&compressed, mut text) = rest.split_first()?;
        text = text.get(1..)?;
        for _ in 0..2 {
            text = text.get(find(text, b"\0")? + 1..)?;
        }
        match compressed {
            0 => Some(text.to_vec()),
            _ => miniz_oxide::inflate::decompress_to_vec_zlib_with_limit(text, PNG_TEXT_MAX).ok(),
        }
    })
}

/// The XMP packet with each `tiff:Orientation` value, an attribute's or an element's, set to 1,
/// for pixels turned upright by it, as [`upright_exif`] does for the EXIF.
pub(crate) fn upright_xmp(xmp: &[u8]) -> Vec<u8> {
    const NAME: &[u8] = b"tiff:Orientation";
    let mut xmp = xmp.to_vec();
    let mut at = 0;
    while let Some(found) = find(&xmp[at..], NAME) {
        let end = at + found + NAME.len();
        let value = match xmp.get(end) {
            Some(b'=') => xmp
                .get(end + 1)
                .filter(|q| b"\"'".contains(q))
                .map(|_| end + 2),
            Some(b'>') => Some(end + 1),
            _ => None,
        };
        if let Some(value) = value
            && xmp.get(value).is_some_and(|b| (b'2'..=b'8').contains(b))
            && xmp.get(value + 1).is_some_and(|b| b"\"'<".contains(b))
        {
            xmp[value] = b'1';
        }
        at = end;
    }
    xmp
}

/// A JPEG is HDR when it carries a gain map: XMP in the hdrgm namespace or Apple's gain map
/// namespace, or an ISO 21496-1 segment, in the primary image or any image after it. A
/// Multi-Picture Format index alone is not: cameras write one for their previews.
pub(crate) fn jpeg_is_hdr(input: &[u8]) -> bool {
    jpeg_images(input).iter().any(marks_gain_map)
}

/// Whether an image of the file has XMP in Apple's gain map namespace.
fn marks_apple_gain_map(jpeg: &Jpeg<'_>) -> bool {
    jpeg.segments().any(|(marker, data)| {
        matches!(Segment::of(marker, data), Segment::Xmp | Segment::XmpPart)
            && contains(data, APPLE_GAIN_MAP_NAMESPACE)
    })
}

/// Whether an image of the file has gain map metadata.
fn marks_gain_map(jpeg: &Jpeg<'_>) -> bool {
    jpeg.segments()
        .any(|(marker, data)| match Segment::of(marker, data) {
            Segment::Xmp | Segment::XmpPart => {
                GAIN_MAP_NAMESPACES.iter().any(|ns| contains(data, ns))
            }
            Segment::GainMap => true,
            _ => false,
        })
}

/// An HDR JPEG without the metadata the policy removes, blanked where it is, in every image of
/// the file. The size and every offset stay, so the gain map and the index that points to it
/// stay valid. None when nothing changes.
///
/// Removing the location zeroes the GPS IFD and its values, replaces the values of XMP GPS
/// properties with spaces, and zeroes comments that mention GPS and the segments that are not
/// read ([`Segment::Unread`]). Removing other metadata zeroes the value of every EXIF entry but
/// the orientation and the structure ([`EXIF_STRUCTURE`]) and the thumbnail, Photoshop
/// resources, every comment, and the segments that are not read. A block that cannot be read
/// is zeroed whole. So is everything in the file that is not in an image it can read: what
/// comes after the last image, such as a Motion Photo video, anything after the primary that
/// the Multi-Picture Format index does not list ([`listed_images`]), and a listed image that
/// cannot be read.
///
/// XMP keeps all but its location: the gain map's own metadata (hdrgm) can be in it, so other
/// XMP properties, such as the creator tool or a rating, are left. So does the EXIF maker note
/// when the gain map is Apple's, as its headroom is there. These are the only places other
/// metadata can stay with Keep other metadata off.
pub(crate) fn blank_metadata(input: &[u8], policy: MetadataPolicy) -> Option<Blanked> {
    if policy.keeps_everything() {
        return None;
    }
    let mut output = input.to_vec();
    // Segments are slices of the input, so their offset is where they start in it.
    let offset = |data: &[u8]| data.as_ptr() as usize - input.as_ptr() as usize;
    let Listed {
        images,
        gain_map_lost,
    } = listed_images(input);
    let apple = images.iter().any(marks_apple_gain_map);
    // An Apple gain map's headroom is in the primary's EXIF maker note: that EXIF block zeroed
    // whole takes it.
    let mut maker_note_lost = false;
    for (i, jpeg) in images.iter().enumerate() {
        for (marker, data) in jpeg.segments() {
            let at = offset(data);
            let range = at..at + data.len();
            match Segment::of(marker, data) {
                Segment::Exif => {
                    let mut tiff = data[EXIF_TAG.len()..].to_vec();
                    let mut unreadable = false;
                    if policy.remove_location {
                        match Tiff::new(&tiff).and_then(|t| t.without_location()) {
                            Some(Some(blanked)) => tiff = blanked,
                            Some(None) => {}
                            None => unreadable = true,
                        }
                    }
                    if !policy.keep_other && !unreadable {
                        match Tiff::new(&tiff).and_then(|t| t.without_other(apple)) {
                            Some(blanked) => tiff = blanked,
                            None => unreadable = true,
                        }
                    }
                    if unreadable {
                        tiff.fill(0);
                        maker_note_lost |= apple && i == 0;
                    }
                    output[at + EXIF_TAG.len()..range.end].copy_from_slice(&tiff);
                }
                Segment::Xmp if policy.remove_location => {
                    blank_xmp_location(&mut output[at + XMP_TAG.len()..range.end])
                }
                Segment::Photoshop if !policy.keep_other => {
                    output[at + PHOTOSHOP_TAG.len()..range.end].fill(0)
                }
                Segment::Photoshop if policy.remove_location => {
                    // The EXIF and XMP resources are zeroed whole; a block that cannot be read
                    // too.
                    let found =
                        photoshop_location(data, PHOTOSHOP_TAG.len()).unwrap_or_else(|| {
                            std::iter::once(PHOTOSHOP_TAG.len()..data.len()).collect()
                        });
                    for resource in found {
                        output[at + resource.start..at + resource.end].fill(0);
                    }
                }
                Segment::Comment if !policy.keeps_other(contains(data, b"GPS")) => {
                    output[range].fill(0)
                }
                Segment::Unread if !policy.keeps_other(true) => output[range].fill(0),
                Segment::Jfif if !policy.keep_other && data.len() > JFIF_HEADER => {
                    output[at + JFIF_HEADER..range.end].fill(0)
                }
                // The parts of a long XMP packet are blanked below, joined. The rest is what
                // the file needs, or what the policy keeps.
                Segment::Xmp
                | Segment::XmpPart
                | Segment::Photoshop
                | Segment::Comment
                | Segment::Unread
                | Segment::Jfif
                | Segment::Adobe
                | Segment::Icc
                | Segment::Index
                | Segment::GainMap
                | Segment::NotMetadata => {}
            }
        }
    }
    // The parts of long packets are blanked joined, so a GPS name split over two parts is seen.
    if policy.remove_location {
        let parts = extended_xmp_parts(images.iter().flat_map(|jpeg| jpeg.segments()));
        let mut joined = parts.concat();
        blank_xmp_location(&mut joined);
        let mut blanked = joined.as_slice();
        for part in parts {
            let at = offset(part);
            let (this, rest) = blanked.split_at(part.len());
            output[at..at + part.len()].copy_from_slice(this);
            blanked = rest;
        }
    }
    // What is not in an image, such as a Motion Photo video after the last one, or an image
    // that cannot be read, is zeroed: the same as a JPEG that is not HDR loses it.
    fill_outside(
        &mut output,
        images
            .iter()
            .map(|jpeg| offset(jpeg.whole)..offset(jpeg.whole) + jpeg.whole.len()),
        0,
    );
    if output == input {
        return None;
    }
    let gain_maps = |file: &[u8]| {
        jpeg_images(file)
            .iter()
            .filter(|j| marks_gain_map(j))
            .count()
    };
    let flattened = gain_map_lost || maker_note_lost || gain_maps(&output) < gain_maps(input);
    Some(Blanked {
        bytes: output,
        flattened,
    })
}

/// An HDR JPEG with metadata blanked where it is ([`blank_metadata`]).
pub(crate) struct Blanked {
    pub bytes: Vec<u8>,
    /// What makes the image HDR went with the metadata: the gain map image was zeroed because it
    /// cannot be read ([`Listed::gain_map_lost`]), an image lost its gain map metadata, such as
    /// when an XMP packet had to be blanked whole, or an Apple gain map lost the EXIF maker note
    /// that holds its headroom, as when the EXIF block cannot be read. The output shows as SDR.
    pub flattened: bool,
}

/// What a JPEG segment is to the metadata policy: one list for [`strip_jpeg`], which drops
/// segments, and [`blank_metadata`], which blanks them where they are.
enum Segment {
    /// EXIF (APP1).
    Exif,
    /// An XMP packet (APP1).
    Xmp,
    /// A part of a long XMP packet (APP1, ExtendedXMP).
    XmpPart,
    /// Photoshop image resources (APP13).
    Photoshop,
    /// JFIF (APP0): decoders need its header; its thumbnail is other metadata.
    Jfif,
    /// Adobe's color transform (APP14): decoders need it.
    Adobe,
    /// The ICC profile (APP2): the image's colors.
    Icc,
    /// The Multi-Picture Format index (APP2): the file's size and offsets.
    Index,
    /// ISO 21496-1 gain map metadata (APP2).
    GainMap,
    /// A comment.
    Comment,
    /// Any other application segment, C2PA content credentials (APP11) among them: it is not
    /// read, so it may hold a location in any form.
    Unread,
    /// Not an application segment or a comment: tables, frame and scan headers.
    NotMetadata,
}

impl Segment {
    fn of(marker: u8, data: &[u8]) -> Self {
        match marker {
            0xE1 if data.starts_with(EXIF_TAG) => Self::Exif,
            0xE1 if data.starts_with(XMP_TAG) => Self::Xmp,
            0xE1 if data.starts_with(XMP_EXTENSION_TAG) => Self::XmpPart,
            0xED if data.starts_with(PHOTOSHOP_TAG) => Self::Photoshop,
            0xE0 if data.starts_with(JFIF_TAG) => Self::Jfif,
            0xEE if data.starts_with(ADOBE_TAG) => Self::Adobe,
            0xE2 if data.starts_with(ICC_TAG) => Self::Icc,
            0xE2 if data.starts_with(MPF_TAG) => Self::Index,
            0xE2 if data.starts_with(ISO_GAIN_MAP_TAG) => Self::GainMap,
            0xFE => Self::Comment,
            0xE0..=0xEF => Self::Unread,
            _ => Self::NotMetadata,
        }
    }
}

/// Replaces the values of XMP properties whose name has GPS in it with spaces: the text
/// between the quotes of an attribute, or inside an element. The XML stays well formed. When a
/// GPS name is left whose value is in another layout ([`xmp_location_left`]), everything but the
/// gain map's settings is replaced with spaces ([`gain_map_xmp`]), so an HDR image stays HDR;
/// when the location is in those settings too, or there are none, the whole packet is.
fn blank_xmp_location(xmp: &mut [u8]) {
    blank_xmp_values(xmp);
    if !xmp_location_left(xmp) {
        return;
    }
    let kept = gain_map_xmp(xmp).unwrap_or_default();
    fill_outside(xmp, kept.iter().cloned(), b' ');
    if kept.is_empty() || xmp_location_left(xmp) {
        xmp.fill(b' ');
    }
}

/// Where the gain map's settings are in an XMP packet, in order: the start of the packet up to
/// the end of the `rdf:RDF` start tag, each `rdf:Description` element that mentions hdrgm, and
/// the end of the packet from the last `</rdf:RDF>` on. With only these kept, the XML stays
/// well formed. Empty when no description mentions hdrgm; None when the packet cannot be read.
fn gain_map_xmp(xmp: &[u8]) -> Option<Vec<std::ops::Range<usize>>> {
    const OPEN: &[u8] = b"<rdf:Description";
    const CLOSE: &[u8] = b"</rdf:Description>";
    // The end of the start tag at `at`, and whether it closes itself.
    let tag_end = |at: usize, limit: usize| -> Option<(usize, bool)> {
        let end = at + find(&xmp[at..limit], b">")? + 1;
        Some((end, xmp[end - 2] == b'/'))
    };
    let rdf = find(xmp, b"<rdf:RDF")?;
    let (head, _) = tag_end(rdf, xmp.len())?;
    let tail = xmp
        .windows(b"</rdf:RDF>".len())
        .rposition(|w| w == b"</rdf:RDF>")?;
    if tail < head {
        return None;
    }
    let mut kept = Vec::new();
    let mut at = head;
    while let Some(found) = find(&xmp[at..tail], OPEN) {
        let start = at + found;
        let (mut end, closed) = tag_end(start, tail)?;
        // Nested descriptions: count them in and out.
        let mut depth = usize::from(!closed);
        while depth > 0 {
            let open = find(&xmp[end..tail], OPEN);
            let close = find(&xmp[end..tail], CLOSE)?;
            match open {
                Some(open) if open < close => {
                    let (next, closed) = tag_end(end + open, tail)?;
                    depth += usize::from(!closed);
                    end = next;
                }
                _ => {
                    depth -= 1;
                    end += close + CLOSE.len();
                }
            }
        }
        if contains(&xmp[start..end], b"hdrgm") {
            kept.push(start..end);
        }
        at = end;
    }
    if kept.is_empty() {
        return Some(kept);
    }
    kept.insert(0, 0..head);
    kept.push(tail..xmp.len());
    Some(kept)
}

fn blank_xmp_values(xmp: &mut [u8]) {
    let mut at = 0;
    while let Some(found) = find(&xmp[at..], b"GPS") {
        let mut i = at + found + 3;
        while i < xmp.len() && (xmp[i].is_ascii_alphanumeric() || xmp[i] == b'_') {
            i += 1;
        }
        match xmp.get(i) {
            Some(b'=') => {
                if let Some(&quote @ (b'"' | b'\'')) = xmp.get(i + 1) {
                    let start = i + 2;
                    let end = find(&xmp[start..], &[quote]).map_or(xmp.len(), |e| start + e);
                    xmp[start..end].fill(b' ');
                    i = end;
                }
            }
            Some(b'>') => {
                let start = i + 1;
                let end = find(&xmp[start..], b"<").map_or(xmp.len(), |e| start + e);
                xmp[start..end].fill(b' ');
                i = end;
            }
            _ => {}
        }
        at = i.max(at + found + 3);
    }
}

/// Whether a GPS name in the XMP may still have a value: every one must be an attribute whose
/// value is blank (`Name="  "`), an element whose text is blank and ends at the next tag
/// (`<p:Name>  </p:Name>`), or that closing tag. Any other layout counts as a value.
fn xmp_location_left(xmp: &[u8]) -> bool {
    let blank = |bytes: &[u8]| bytes.iter().all(|b| b" \t\r\n".contains(b));
    let mut at = 0;
    while let Some(found) = find(&xmp[at..], b"GPS") {
        let start = at + found;
        let mut name_start = start;
        while name_start > 0
            && (xmp[name_start - 1].is_ascii_alphanumeric() || b"_:".contains(&xmp[name_start - 1]))
        {
            name_start -= 1;
        }
        let closing = name_start >= 2 && &xmp[name_start - 2..name_start] == b"</";
        let mut end = start + 3;
        while end < xmp.len() && (xmp[end].is_ascii_alphanumeric() || xmp[end] == b'_') {
            end += 1;
        }
        let safe = match xmp.get(end) {
            Some(b'>') if closing => true,
            Some(b'>') => {
                let text = &xmp[end + 1..];
                let next = find(text, b"<");
                next.is_some_and(|n| blank(&text[..n]) && text[n..].starts_with(b"</"))
            }
            Some(b'=') => match xmp.get(end + 1) {
                Some(&quote @ (b'"' | b'\'')) => {
                    let value = &xmp[end + 2..];
                    find(value, &[quote]).is_some_and(|n| blank(&value[..n]))
                }
                _ => false,
            },
            _ => false,
        };
        if !safe {
            return true;
        }
        at = end;
    }
    false
}

/// Where, in Photoshop resources that start at `resources_at`, the data of each resource that
/// may hold a location is: the EXIF and XMP resources. None when the resources cannot be read.
fn photoshop_location(data: &[u8], resources_at: usize) -> Option<Vec<std::ops::Range<usize>>> {
    let mut found = Vec::new();
    let mut at = resources_at;
    while at < data.len() {
        // 8BIM, the ID, the name (a length byte and the text, padded to an even length), the
        // data's size and the data, padded to an even length.
        if data.get(at..at + 4)? != b"8BIM" {
            return None;
        }
        let id = u16::from_be_bytes(*data.get(at + 4..)?.first_chunk()?);
        let name = usize::from(*data.get(at + 6)?);
        let size_at = at + 6 + (1 + name).next_multiple_of(2);
        let size =
            usize::try_from(u32::from_be_bytes(*data.get(size_at..)?.first_chunk()?)).ok()?;
        let start = size_at + 4;
        let end = start.checked_add(size)?;
        data.get(start..end)?;
        if matches!(id, PHOTOSHOP_EXIF | PHOTOSHOP_XMP) {
            found.push(start..end);
        }
        at = end + size % 2;
    }
    Some(found)
}

/// The data of the ExtendedXMP parts among `segments`, in the order of the packets they make up:
/// by GUID, then by offset in the packet. All of a part too short for its header is data, so
/// nothing in it goes unchecked.
fn extended_xmp_parts<'a>(segments: impl Iterator<Item = (u8, &'a [u8])>) -> Vec<&'a [u8]> {
    let mut parts: Vec<(&[u8], u32, &[u8])> = segments
        .filter(|&(marker, data)| matches!(Segment::of(marker, data), Segment::XmpPart))
        .map(|(_, data)| {
            let header = &data[XMP_EXTENSION_TAG.len()..];
            let guid = header.get(..XMP_EXTENSION_GUID).unwrap_or_default();
            let offset = header
                .get(XMP_EXTENSION_OFFSET_AT..XMP_EXTENSION_HEADER)
                .and_then(|o| o.try_into().ok())
                .map_or(0, u32::from_be_bytes);
            let part = header.get(XMP_EXTENSION_HEADER..).unwrap_or(header);
            (guid, offset, part)
        })
        .collect();
    parts.sort_by_key(|&(guid, offset, _)| (guid, offset));
    parts.into_iter().map(|(_, _, part)| part).collect()
}

/// Fills every byte outside the `kept` ranges, which are in order and do not overlap, with
/// `fill`.
fn fill_outside(bytes: &mut [u8], kept: impl Iterator<Item = std::ops::Range<usize>>, fill: u8) {
    let mut end = 0;
    for range in kept {
        bytes[end..range.start].fill(fill);
        end = range.end;
    }
    bytes[end..].fill(fill);
}

fn keep_if(keep: bool) -> Fate {
    if keep { Fate::Keep } else { Fate::Drop }
}

fn find(bytes: &[u8], needle: &[u8]) -> Option<usize> {
    bytes.windows(needle.len()).position(|w| w == needle)
}

pub(crate) fn contains(bytes: &[u8], needle: &[u8]) -> bool {
    find(bytes, needle).is_some()
}

/// A piece of a JPEG file: a marker segment, or bytes copied as they are (the start and end
/// of image, markers with no length, fill bytes, and the entropy-coded data of a scan).
enum Piece<'a> {
    /// A marker with a length: its code and its data, without the length.
    Segment {
        marker: u8,
        data: &'a [u8],
    },
    Raw(&'a [u8]),
}

/// A JPEG file in pieces, up to and with its end of image; anything after it is `trailer`.
struct Jpeg<'a> {
    pieces: Vec<Piece<'a>>,
    /// The bytes the pieces cover: the file without the trailer.
    whole: &'a [u8],
    trailer: &'a [u8],
}

impl<'a> Jpeg<'a> {
    fn segments(&self) -> impl Iterator<Item = (u8, &'a [u8])> + '_ {
        self.pieces.iter().filter_map(|piece| match *piece {
            Piece::Segment { marker, data } => Some((marker, data)),
            Piece::Raw(_) => None,
        })
    }
}

/// Splits a JPEG into pieces, the one reading of JPEG structure for stripping, copying into
/// re-encodes and HDR detection. It reads more than zune-jpeg accepts, so nothing zune-jpeg
/// decodes is refused: bytes between segments, fill bytes, markers with no length (TEM and
/// RSTn) before the scan, segments between scans, and a file that ends without an end of
/// image. None when the file does not start with a start of image, or a segment's length runs
/// past the end.
fn walk_jpeg(input: &[u8]) -> Option<Jpeg<'_>> {
    walk(input).ok()
}

/// [`walk_jpeg`], with where the walk failed: the offset of the segment that cannot be read.
fn walk(input: &[u8]) -> Result<Jpeg<'_>, usize> {
    if !input.starts_with(&[0xFF, 0xD8]) {
        return Err(0);
    }
    let mut pieces = vec![Piece::Raw(&input[..2])];
    let mut at = 2;
    loop {
        // Anything up to the next marker: 0xFF, then a code that is not fill (0xFF) or a
        // stuffed zero.
        let start = at;
        while at < input.len()
            && !(input[at] == 0xFF && input.get(at + 1).is_some_and(|&c| c != 0xFF && c != 0))
        {
            at += 1;
        }
        if at > start {
            pieces.push(Piece::Raw(&input[start..at.min(input.len())]));
        }
        if at >= input.len() {
            return Ok(Jpeg {
                pieces,
                whole: input,
                trailer: &[],
            });
        }
        let marker = input[at + 1];
        match marker {
            0xD9 => {
                pieces.push(Piece::Raw(&input[at..at + 2]));
                let (whole, trailer) = input.split_at(at + 2);
                return Ok(Jpeg {
                    pieces,
                    whole,
                    trailer,
                });
            }
            0x01 | 0xD0..=0xD8 => {
                pieces.push(Piece::Raw(&input[at..at + 2]));
                at += 2;
                continue;
            }
            _ => {}
        }
        let failed = at;
        let len = usize::from(u16::from_be_bytes([
            *input.get(at + 2).ok_or(failed)?,
            *input.get(at + 3).ok_or(failed)?,
        ]));
        if len < 2 {
            return Err(failed);
        }
        let data = input.get(at + 4..at + 2 + len).ok_or(failed)?;
        pieces.push(Piece::Segment { marker, data });
        at += 2 + len;
        if marker == 0xDA {
            // The scan's entropy-coded data runs to the next marker that is not a stuffed zero,
            // a restart marker or fill.
            let start = at;
            while at < input.len() {
                if input[at] == 0xFF {
                    match input.get(at + 1) {
                        Some(0x00 | 0xD0..=0xD7) => at += 2,
                        Some(0xFF) => at += 1,
                        _ => break,
                    }
                } else {
                    at += 1;
                }
            }
            if at > start {
                pieces.push(Piece::Raw(&input[start..at.min(input.len())]));
            }
            at = at.min(input.len());
        }
    }
}

/// The primary image and every image found after its end of image, such as a gain map or a
/// preview: for telling whether the file is HDR. Empty when the primary cannot be read. Each search for the next image starts after
/// what the last walk read, whether it ended in an image or failed, so every byte is walked at
/// most once.
fn jpeg_images(input: &[u8]) -> Vec<Jpeg<'_>> {
    let Some(primary) = walk_jpeg(input) else {
        return Vec::new();
    };
    let trailer = primary.trailer;
    let mut images = vec![primary];
    let mut at = 0;
    while let Some(found) = find(&trailer[at..], &[0xFF, 0xD8, 0xFF]) {
        let start = at + found;
        match walk(&trailer[start..]) {
            Ok(image) => {
                let end = trailer.len() - image.trailer.len();
                images.push(image);
                at = end.max(start + 3);
            }
            Err(failed) => at = start + failed.max(3),
        }
    }
    images
}

/// The images of a file with a Multi-Picture Format index, such as a gain-map JPEG.
struct Listed<'a> {
    /// The primary image, then each image after it that the index lists, read from where the
    /// index says, in file order.
    images: Vec<Jpeg<'a>>,
    /// A listed image that cannot be read, lies outside the file or overlaps the image before it
    /// is the gain map, or may be ([`listed_kind`]; any may be when the primary has gain map
    /// metadata) and no intact image is; with no index, an image right after the primary,
    /// which only the primary's XMP lists (a GContainer), is not kept; or the primary cannot be
    /// read.
    gain_map_lost: bool,
}

/// The primary image and the images after it that its Multi-Picture Format index lists. Data
/// after the primary that only looks like a JPEG, such as in a Motion Photo video, is not an
/// image here. No images when the primary cannot be read.
fn listed_images(input: &[u8]) -> Listed<'_> {
    let Some(primary) = walk_jpeg(input) else {
        return Listed {
            images: Vec::new(),
            gain_map_lost: true,
        };
    };
    let mut entries = mpf_entries(input, &primary);
    entries.sort_unstable();
    let mut end = primary.whole.len();
    let primary_is_hdr = marks_gain_map(&primary);
    let mut listed = Listed {
        gain_map_lost: entries.is_empty() && walk(primary.trailer).is_ok(),
        images: vec![primary],
    };
    // An unreadable image that may be the gain map, and an intact one that is. When the primary
    // has gain map metadata, any unreadable image may be: a type code can be wrong.
    let (mut maybe_lost, mut kept) = (false, false);
    for MpfEntry {
        start,
        size,
        mpf_type,
    } in entries
    {
        let image = start
            .checked_add(size)
            .filter(|_| start >= end)
            .and_then(|stop| input.get(start..stop))
            .and_then(|bytes| walk(bytes).ok());
        match image {
            Some(image) => {
                end = start + image.whole.len();
                kept |= marks_gain_map(&image);
                listed.images.push(image);
            }
            None => match listed_kind(
                input
                    .get(start..start.saturating_add(size).min(input.len()))
                    .unwrap_or_default(),
                mpf_type,
            ) {
                Kind::GainMap => listed.gain_map_lost = true,
                Kind::Unknown => maybe_lost = true,
                Kind::Other => maybe_lost |= primary_is_hdr,
            },
        }
    }
    listed.gain_map_lost |= maybe_lost && !kept;
    listed
}

/// What a listed image is, told from its bytes and its MPF type code, not where it is.
enum Kind {
    /// It has gain map metadata (hdrgm, Apple's or ISO 21496-1), as every gain map does.
    GainMap,
    /// The index lists it as a thumbnail, such as a preview, or as a frame of a multi-frame
    /// image, such as a depth map.
    Other,
    Unknown,
}

/// What a listed image that cannot be read is ([`Kind`]): `bytes` are what the index points
/// to, as far as the file goes, and `mpf_type` its MPF type code. Gain map metadata is looked
/// for in the bytes, since the image cannot be walked.
fn listed_kind(bytes: &[u8], mpf_type: u32) -> Kind {
    /// MPF type codes: large thumbnails are 0x01xxxx, multi-frame images 0x02xxxx.
    const THUMBNAIL_OR_FRAME: std::ops::RangeInclusive<u32> = 0x01_0000..=0x02_FFFF;
    if GAIN_MAP_NAMESPACES
        .iter()
        .chain([&ISO_GAIN_MAP_TAG])
        .any(|mark| contains(bytes, mark))
    {
        Kind::GainMap
    } else if THUMBNAIL_OR_FRAME.contains(&(mpf_type & 0x00FF_FFFF)) {
        Kind::Other
    } else {
        Kind::Unknown
    }
}

/// An image after the primary, as the primary's Multi-Picture Format index lists it.
#[derive(PartialEq, Eq, PartialOrd, Ord)]
struct MpfEntry {
    /// Where it starts in the file.
    start: usize,
    size: usize,
    /// Its attributes: the type code is in the low 24 bits.
    mpf_type: u32,
}

/// The MP Entry tag of a Multi-Picture Format index: [`MP_ENTRY_SIZE`] bytes for each image,
/// its attributes at 0, its size at [`MP_ENTRY_SIZE_AT`] and its offset at
/// [`MP_ENTRY_OFFSET_AT`].
const MP_ENTRY: u16 = 0xB002;
const MP_ENTRY_SIZE: usize = 16;
const MP_ENTRY_SIZE_AT: usize = 4;
const MP_ENTRY_OFFSET_AT: usize = 8;

/// Each image after the primary that the primary's Multi-Picture Format index lists
/// ([`MpfEntry`]). The index counts offsets from its own TIFF header; the primary is the entry
/// at offset 0. Empty when there is no index or it cannot be read.
fn mpf_entries(input: &[u8], primary: &Jpeg<'_>) -> Vec<MpfEntry> {
    let Some(index) = primary
        .segments()
        .find(|&(marker, data)| matches!(Segment::of(marker, data), Segment::Index))
        .map(|(_, data)| &data[MPF_TAG.len()..])
    else {
        return Vec::new();
    };
    let header_at = index.as_ptr() as usize - input.as_ptr() as usize;
    let Some(tiff) = Tiff::new(index) else {
        return Vec::new();
    };
    let Some(entry) = tiff.find(MP_ENTRY) else {
        return Vec::new();
    };
    (0..entry.size / MP_ENTRY_SIZE)
        .filter_map(|i| {
            let at = entry.value_at + i * MP_ENTRY_SIZE;
            let size = usize::try_from(tiff.u32(at + MP_ENTRY_SIZE_AT)?).ok()?;
            let offset = usize::try_from(tiff.u32(at + MP_ENTRY_OFFSET_AT)?).ok()?;
            if offset == 0 {
                return None;
            }
            Some(MpfEntry {
                start: header_at.checked_add(offset)?,
                size,
                mpf_type: tiff.u32(at)?,
            })
        })
        .collect()
}

/// What the policy leaves of an EXIF block (a TIFF file, without the APP1 prefix).
///
/// Keeping other metadata but not the location blanks the GPS IFD where it is, so every other
/// offset in the block stays valid. Otherwise the block is rebuilt with only the orientation,
/// when it is not 1, and the GPS IFD when the location is kept.
fn filter_exif(tiff: &[u8], policy: MetadataPolicy) -> Fate {
    match (policy.keep_other, policy.remove_location) {
        (true, false) => Fate::Keep,
        (true, true) => match Tiff::new(tiff).and_then(|t| t.without_location()) {
            Some(Some(blanked)) => Fate::Replace(blanked),
            Some(None) => Fate::Keep,
            None => Fate::Drop,
        },
        (false, remove_location) => {
            let Some(tiff) = Tiff::new(tiff) else {
                return Fate::Drop;
            };
            let orientation = tiff.orientation().filter(|&o| o != 1);
            let gps = if remove_location { None } else { tiff.gps() };
            if orientation.is_none() && gps.is_none() {
                return Fate::Drop;
            }
            // A block too large to rebuild is malformed: it goes whole.
            match tiff.minimal(orientation, gps.as_deref()) {
                Some(minimal) => Fate::Replace(minimal),
                None => Fate::Drop,
            }
        }
    }
}

/// The orientation, 1 to 8, in an EXIF block (a TIFF file, without the APP1 prefix).
pub(crate) fn exif_orientation(tiff: &[u8]) -> Option<u16> {
    Tiff::new(tiff)?.orientation()
}

/// An EXIF block for an output whose pixels were turned upright: a copy with the orientation
/// set to 1 where it is. An orientation that is not one SHORT, as the standard says, was not
/// read and the pixels were not turned by it; it is rewritten as a SHORT of 1 too, so no viewer
/// turns them. None when the block holds nothing but the orientation, or cannot be read.
pub(crate) fn upright_exif(tiff: &[u8]) -> Option<Vec<u8>> {
    let read = Tiff::new(tiff)?;
    let first = read.first_ifd()?;
    if first.iter().all(|e| e.tag == ORIENTATION)
        && read.next_ifd(read.first_ifd_at()?, &first)? == 0
    {
        return None;
    }
    let mut copy = tiff.to_vec();
    if let Some(entry) = first.iter().find(|e| e.tag == ORIENTATION) {
        let (kind, count, one) = if read.big_endian {
            (SHORT.to_be_bytes(), 1u32.to_be_bytes(), 1u16.to_be_bytes())
        } else {
            (SHORT.to_le_bytes(), 1u32.to_le_bytes(), 1u16.to_le_bytes())
        };
        // After the tag: the type, the count, and the value, padded to the four bytes of the
        // value field.
        let rewritten = [kind.as_slice(), &count, &one, &[0, 0]].concat();
        copy[entry.at + 2..entry.at + 12].copy_from_slice(&rewritten);
    }
    Some(copy)
}

/// An IFD entry: tag, type, count, and where its value is.
#[derive(Clone, Copy)]
struct Entry {
    tag: u16,
    kind: u16,
    count: u32,
    /// Offset of the 12-byte entry itself.
    at: usize,
    /// Offset and length of the value: inside the entry when it fits in four bytes.
    value_at: usize,
    size: usize,
}

/// A TIFF file, as EXIF carries it, read with every offset checked.
struct Tiff<'a> {
    data: &'a [u8],
    big_endian: bool,
}

impl<'a> Tiff<'a> {
    fn new(data: &'a [u8]) -> Option<Self> {
        let big_endian = match data.get(..4)? {
            b"MM\0\x2a" => true,
            b"II\x2a\0" => false,
            _ => return None,
        };
        Some(Self { data, big_endian })
    }

    fn u16(&self, at: usize) -> Option<u16> {
        let bytes = *self.data.get(at..at.checked_add(2)?)?.first_chunk::<2>()?;
        Some(if self.big_endian {
            u16::from_be_bytes(bytes)
        } else {
            u16::from_le_bytes(bytes)
        })
    }

    fn u32(&self, at: usize) -> Option<u32> {
        let bytes = *self.data.get(at..at.checked_add(4)?)?.first_chunk::<4>()?;
        Some(if self.big_endian {
            u32::from_be_bytes(bytes)
        } else {
            u32::from_le_bytes(bytes)
        })
    }

    /// The entries of the IFD at `at`. None when any of them is out of bounds.
    fn entries(&self, at: usize) -> Option<Vec<Entry>> {
        let count = usize::from(self.u16(at)?);
        (0..count)
            .map(|i| {
                let at = at + 2 + 12 * i;
                let (tag, kind, count) = (self.u16(at)?, self.u16(at + 2)?, self.u32(at + 4)?);
                let unit = match kind {
                    1 | 2 | 6 | 7 => 1,
                    3 | 8 => 2,
                    4 | 9 | 11 | 13 => 4,
                    5 | 10 | 12 => 8,
                    _ => return None,
                };
                let size = usize::try_from(count).ok()?.checked_mul(unit)?;
                // The whole 12-byte entry is in the block, the 4-byte value field included.
                self.data.get(at..at + 12)?;
                let value_at = if size <= 4 {
                    at + 8
                } else {
                    usize::try_from(self.u32(at + 8)?).ok()?
                };
                self.data.get(value_at..value_at.checked_add(size)?)?;
                Some(Entry {
                    tag,
                    kind,
                    count,
                    at,
                    value_at,
                    size,
                })
            })
            .collect()
    }

    fn first_ifd_at(&self) -> Option<usize> {
        usize::try_from(self.u32(4)?).ok()
    }

    /// The offset of the IFD after the one at `at` with these entries; 0 when there is none.
    fn next_ifd(&self, at: usize, entries: &[Entry]) -> Option<usize> {
        usize::try_from(self.u32(ifd_span(at, entries.len()).end - 4)?).ok()
    }

    fn first_ifd(&self) -> Option<Vec<Entry>> {
        self.entries(self.first_ifd_at()?)
    }

    fn find(&self, tag: u16) -> Option<Entry> {
        self.first_ifd()?.into_iter().find(|e| e.tag == tag)
    }

    /// The orientation, 1 to 8, from the first IFD.
    fn orientation(&self) -> Option<u16> {
        let entry = self.find(ORIENTATION)?;
        (entry.kind == SHORT && entry.count == 1)
            .then(|| self.u16(entry.value_at))
            .flatten()
            .filter(|o| (1..=8).contains(o))
    }

    /// The offset a pointer entry holds: one LONG or IFD. None when it holds something else.
    fn pointer(&self, entry: &Entry) -> Option<usize> {
        (matches!(entry.kind, LONG | IFD) && entry.count == 1)
            .then(|| self.u32(entry.value_at))
            .flatten()
            .and_then(|at| usize::try_from(at).ok())
    }

    /// Offset of the GPS IFD.
    fn gps_at(&self) -> Option<usize> {
        self.pointer(&self.find(GPS_IFD)?)
    }

    fn gps(&self) -> Option<Vec<Entry>> {
        self.entries(self.gps_at()?).filter(|e| !e.is_empty())
    }

    /// A copy with the GPS IFD emptied and its values zeroed, so no trace of the location is
    /// left. Some(None) when there is no GPS IFD; None when it cannot be read.
    fn without_gps(&self) -> Option<Option<Vec<u8>>> {
        if self.find(GPS_IFD).is_none() {
            return self.first_ifd().map(|_| None);
        }
        let at = self.gps_at()?;
        let entries = self.entries(at)?;
        let mut copy = self.data.to_vec();
        for entry in &entries {
            copy[entry.value_at..entry.value_at + entry.size].fill(0);
        }
        // A count of 0 is an empty IFD.
        let end = ifd_span(at, entries.len()).end.min(copy.len());
        copy[at..end].fill(0);
        Some(Some(copy))
    }

    /// [`Self::without_gps`], and with the blocks EXIF carries zeroed when they may hold a
    /// location: XMP that mentions GPS, Photoshop resources with EXIF or XMP or that cannot be
    /// read, and a thumbnail with EXIF, XMP or GPS in it. Some(None) when nothing changes; None
    /// when the GPS IFD cannot be read.
    fn without_location(&self) -> Option<Option<Vec<u8>>> {
        let mut copy = self.without_gps()?;
        let mut zero = |range: std::ops::Range<usize>| {
            copy.get_or_insert_with(|| self.data.to_vec())[range].fill(0);
        };
        let first_at = self.first_ifd_at()?;
        let first = self.entries(first_at)?;
        for entry in &first {
            let value = &self.data[entry.value_at..entry.value_at + entry.size];
            let may_hold = match entry.tag {
                EXIF_XMP => contains(value, b"GPS"),
                EXIF_PHOTOSHOP => photoshop_location(value, 0).is_none_or(|f| !f.is_empty()),
                _ => false,
            };
            if may_hold {
                zero(entry.value_at..entry.value_at + entry.size);
            }
        }
        let thumbnail = self
            .next_ifd(first_at, &first)
            .filter(|&next| next != 0)
            .and_then(|next| self.entries(next))
            .and_then(|ifd| {
                let at = |tag| self.pointer(ifd.iter().find(|e| e.tag == tag)?);
                let start = at(THUMBNAIL_OFFSET)?;
                let end = start.checked_add(at(THUMBNAIL_LENGTH)?)?;
                self.data.get(start..end).map(|_| start..end)
            });
        if let Some(range) = thumbnail {
            let bytes = &self.data[range.clone()];
            if [EXIF_TAG, XMP_TAG, b"GPS"]
                .iter()
                .any(|tag| contains(bytes, tag))
            {
                zero(range);
            }
        }
        Some(copy)
    }

    /// A copy with every byte zeroed but the header, the first IFD, the EXIF IFD, the
    /// interoperability IFD and the thumbnail's IFD, and in them the values of the orientation
    /// and the structure ([`EXIF_STRUCTURE`]). So every other value goes, the thumbnail too, and
    /// so does what no entry points to. The GPS IFD and its values are left as they are, when
    /// they can be read, and so is the maker note's value when `keep_maker_note` is set. None
    /// when a pointer of the structure or the IFD it points to cannot be read.
    fn without_other(&self, keep_maker_note: bool) -> Option<Vec<u8>> {
        // The value of a pointer: Some(None) when there is none; None when it cannot be read.
        let pointer = |entries: &[Entry], tag: u16| -> Option<Option<usize>> {
            let Some(entry) = entries.iter().find(|e| e.tag == tag) else {
                return Some(None);
            };
            self.pointer(entry).map(Some)
        };
        let first_at = self.first_ifd_at()?;
        let first = self.entries(first_at)?;
        let mut ifds = Vec::new();
        if let Some(at) = pointer(&first, EXIF_IFD)? {
            let exif = self.entries(at)?;
            if let Some(at) = pointer(&exif, INTEROP_IFD)? {
                ifds.push((at, self.entries(at)?));
            }
            ifds.push((at, exif));
        }
        let next = self.next_ifd(first_at, &first)?;
        if next != 0 {
            ifds.push((next, self.entries(next)?));
        }
        ifds.push((first_at, first));
        let mut copy = vec![0; self.data.len()];
        let mut keep = |range: std::ops::Range<usize>| {
            let range = range.start..range.end.min(self.data.len());
            copy[range.clone()].copy_from_slice(&self.data[range]);
        };
        keep(0..TIFF_HEADER);
        if let Some((at, gps)) = self.gps_at().and_then(|at| Some((at, self.entries(at)?))) {
            keep(ifd_span(at, gps.len()));
            for entry in &gps {
                keep(entry.value_at..entry.value_at + entry.size);
            }
        }
        for (at, entries) in &ifds {
            keep(ifd_span(*at, entries.len()));
        }
        for entry in ifds.iter().flat_map(|(_, entries)| entries) {
            let value = entry.value_at..entry.value_at + entry.size;
            if keep_maker_note && entry.tag == MAKER_NOTE {
                copy[value.clone()].copy_from_slice(&self.data[value]);
            } else if !EXIF_STRUCTURE.contains(&entry.tag) {
                copy[value].fill(0);
            }
        }
        Some(copy)
    }

    /// A new TIFF in the same byte order with only the orientation and the GPS IFD. Values that
    /// several entries share are copied once. None when the result would be larger than
    /// [`MINIMAL_EXIF_MAX`].
    fn minimal(&self, orientation: Option<u16>, gps: Option<&[Entry]>) -> Option<Vec<u8>> {
        let u16b = |v: u16| {
            if self.big_endian {
                v.to_be_bytes()
            } else {
                v.to_le_bytes()
            }
        };
        let u32b = |v: u32| {
            if self.big_endian {
                v.to_be_bytes()
            } else {
                v.to_le_bytes()
            }
        };
        let mut out = self.data[..4].to_vec();
        out.extend_from_slice(&u32b(TIFF_HEADER as u32));
        let first_count = u16::from(orientation.is_some()) + u16::from(gps.is_some());
        let gps_at = ifd_span(TIFF_HEADER, usize::from(first_count)).end;
        out.extend_from_slice(&u16b(first_count));
        if let Some(orientation) = orientation {
            out.extend_from_slice(&u16b(ORIENTATION));
            out.extend_from_slice(&u16b(SHORT));
            out.extend_from_slice(&u32b(1));
            out.extend_from_slice(&u16b(orientation));
            out.extend_from_slice(&[0, 0]);
        }
        if gps.is_some() {
            out.extend_from_slice(&u16b(GPS_IFD));
            out.extend_from_slice(&u16b(LONG));
            out.extend_from_slice(&u32b(1));
            out.extend_from_slice(&u32b(gps_at as u32));
        }
        out.extend_from_slice(&u32b(0));
        if let Some(gps) = gps {
            let data_start = ifd_span(gps_at, gps.len()).end;
            if data_start > MINIMAL_EXIF_MAX {
                return None;
            }
            let mut data = Vec::new();
            // Where each value already copied went: (offset in the input, size) to offset out.
            let mut copied: Vec<((usize, usize), usize)> = Vec::new();
            // An IFD holds at most 65535 entries, so the count fits.
            out.extend_from_slice(&u16b(gps.len() as u16));
            for entry in gps {
                out.extend_from_slice(&self.data[entry.at..entry.at + 8]);
                if entry.size <= 4 {
                    out.extend_from_slice(&self.data[entry.at + 8..entry.at + 12]);
                    continue;
                }
                let key = (entry.value_at, entry.size);
                let value_at = match copied.iter().find(|(k, _)| *k == key) {
                    Some(&(_, value_at)) => value_at,
                    None => {
                        let value_at = data_start + data.len();
                        if value_at + entry.size > MINIMAL_EXIF_MAX {
                            return None;
                        }
                        data.extend_from_slice(
                            &self.data[entry.value_at..entry.value_at + entry.size],
                        );
                        // Values start on a word boundary.
                        if data.len() % 2 == 1 {
                            data.push(0);
                        }
                        copied.push((key, value_at));
                        value_at
                    }
                };
                out.extend_from_slice(&u32b(value_at as u32));
            }
            out.extend_from_slice(&u32b(0));
            out.extend_from_slice(&data);
        }
        Some(out)
    }
}

/// Stripping a PNG: the metadata chunks the policy removes go.
///
/// Metadata chunks are eXIf (filtered as in a JPEG), the text chunks (tEXt, zTXt, iTXt), tIME,
/// caBX (C2PA content credentials) and every ancillary chunk that is not known. With other
/// metadata kept, what may hold a location goes with it: caBX and the chunks that are not
/// known, which are not read, and a text chunk that mentions GPS (inflated first when
/// compressed) or is a "Raw profile type" chunk, whose profile is hex and is not unpacked to
/// look ([`text_may_hold_location`]). Critical chunks and the ancillary chunks that describe
/// the image ([`PNG_IMAGE_CHUNKS`]), color chunks included, are kept. Anything after IEND goes.
fn strip_png(input: &[u8], policy: MetadataPolicy) -> Result<Option<Vec<u8>>, EngineError> {
    if policy.keeps_everything() {
        return Ok(None);
    }
    let chunks = png_chunks(input).ok_or_else(|| EngineError::InvalidPng {
        reason: "its chunks cannot be read to remove metadata".into(),
    })?;
    let mut output = Vec::with_capacity(input.len());
    output.extend_from_slice(crate::PNG_SIGNATURE);
    for chunk in chunks {
        let fate = match chunk.name {
            b"eXIf" => filter_exif(chunk.data, policy),
            b"tEXt" | b"zTXt" | b"iTXt" => {
                keep_if(policy.keeps_other(text_may_hold_location(chunk.name, chunk.data)))
            }
            b"tIME" => keep_if(policy.keep_other),
            // C2PA content credentials can hold the EXIF and its location, which is not read.
            b"caBX" => keep_if(policy.keeps_other(true)),
            name if is_critical(name) || PNG_IMAGE_CHUNKS.contains(&name) => Fate::Keep,
            // A chunk that is not known is not read, so it may hold a location in any form.
            _ => keep_if(policy.keeps_other(true)),
        };
        match fate {
            Fate::Keep => output.extend_from_slice(chunk.whole),
            Fate::Drop => {}
            Fate::Replace(data) => {
                // A rebuilt EXIF block is at most MINIMAL_EXIF_MAX, so its length fits.
                output.extend_from_slice(&(data.len() as u32).to_be_bytes());
                output.extend_from_slice(chunk.name);
                output.extend_from_slice(&data);
                let mut crc = crc32fast::Hasher::new();
                crc.update(chunk.name);
                crc.update(&data);
                output.extend_from_slice(&crc.finalize().to_be_bytes());
            }
        }
    }
    Ok((output != input).then_some(output))
}

/// A critical PNG chunk, which decoders must read: its name starts with an uppercase letter.
fn is_critical(name: &[u8]) -> bool {
    name[0].is_ascii_uppercase()
}

/// A PNG chunk: its name, its data, and the whole chunk with length and CRC.
struct Chunk<'a> {
    name: &'a [u8],
    data: &'a [u8],
    whole: &'a [u8],
}

/// Every chunk up to IEND. None when the file is not a PNG, a chunk runs past its end, or there
/// is no IEND: `decode_png` accepts none of these.
fn png_chunks(input: &[u8]) -> Option<Vec<Chunk<'_>>> {
    if !input.starts_with(crate::PNG_SIGNATURE) {
        return None;
    }
    let mut chunks = Vec::new();
    let mut at = 8;
    loop {
        let len = usize::try_from(u32::from_be_bytes(*input.get(at..)?.first_chunk()?)).ok()?;
        let end = at.checked_add(12)?.checked_add(len)?;
        let whole = input.get(at..end)?;
        let chunk = Chunk {
            name: &whole[4..8],
            data: &whole[8..8 + len],
            whole,
        };
        let last = chunk.name == b"IEND";
        chunks.push(chunk);
        if last {
            return Some(chunks);
        }
        at = end;
    }
}

/// The most a compressed PNG text chunk may inflate to and still be read: XMP, the largest text
/// a camera or editor writes, is well under this. A chunk that inflates past it is refused, so
/// a small chunk cannot take a lot of memory (a zip bomb).
const PNG_TEXT_MAX: usize = 1 << 20;

/// A PNG text chunk that mentions GPS, inflated first when it is compressed, or holds a profile
/// as hex (ImageMagick's "Raw profile type" chunks, such as EXIF, XMP and APP1). A compressed
/// chunk that cannot be read or inflates past [`PNG_TEXT_MAX`] may hold anything.
fn text_may_hold_location(name: &[u8], data: &[u8]) -> bool {
    let keyword = data.split(|&b| b == 0).next().unwrap_or_default();
    if contains(data, b"GPS") || keyword.starts_with(b"Raw profile type") {
        return true;
    }
    let compressed = match name {
        // zTXt: keyword, NUL, the compression method, then the text.
        b"zTXt" => data.get(keyword.len() + 2..),
        // iTXt: keyword, NUL, the compression flag and method, the language and the translated
        // keyword (each ending in NUL), then the text.
        b"iTXt" if data.get(keyword.len() + 1) == Some(&1) => {
            let mut rest = data.get(keyword.len() + 3..);
            for _ in 0..2 {
                rest = rest.and_then(|r| r.get(find(r, b"\0")? + 1..));
            }
            rest
        }
        _ => return false,
    };
    compressed
        .and_then(|z| miniz_oxide::inflate::decompress_to_vec_zlib_with_limit(z, PNG_TEXT_MAX).ok())
        .is_none_or(|text| contains(&text, b"GPS"))
}

/// A PNG is HDR when its cICP chunk has a PQ or HLG transfer, it has an mDCV or cLLI chunk, or
/// its ICC profile says PQ or HLG ([`crate::color::profile_is_hdr`]).
pub(crate) fn png_is_hdr(input: &[u8]) -> bool {
    let Some(chunks) = png_chunks(input) else {
        return false;
    };
    let stated = chunks.iter().any(|c| match c.name {
        b"cICP" => matches!(c.data.get(1), Some(16 | 18)),
        b"mDCV" | b"cLLI" => true,
        _ => false,
    });
    // The png crate reads the header once and inflates the profile, within its memory limits.
    stated
        || (chunks.iter().any(|c| c.name == b"iCCP")
            && crate::png_reader(input, png::Transformations::IDENTITY)
                .ok()
                .and_then(|reader| {
                    reader
                        .info()
                        .icc_profile
                        .as_deref()
                        .map(crate::color::profile_is_hdr)
                })
                .unwrap_or(false))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::jpeg_encode::{Image, hooks};
    use crate::test_common as common;

    /// Encodes with the engine's JPEG encoder while holding the encoder hooks' lock, so the
    /// tests that count encodes or make the encoders fail do not see this one.
    fn encode(image: &Image<'_>, quality: u8, markers: &[(u8, Vec<u8>)]) -> Option<Vec<u8>> {
        let _lock = hooks::LOCK.lock().unwrap_or_else(|e| e.into_inner());
        crate::jpeg_encode::encode(
            image,
            quality,
            markers,
            crate::jpeg_encode::JpegEncoder::Jpegli,
            &crate::budget::Deadline::new(None),
        )
        .ok()
    }

    const ICC: &[u8] = b"ICC_PROFILE\0\x01\x01a stand-in color profile";

    /// C2PA content credentials with a location: a JUMBF box, as a PNG caBX chunk holds it.
    const C2PA: &[u8] = b"\0\0\0\x20jumbc2pa stds.exif GPSLatitude 38,43.2N";

    /// The same credentials as JPEG APP11 data: after the JPEG XT header ("JP", the instance
    /// and the sequence number).
    fn c2pa_app11() -> Vec<u8> {
        [b"JP\0\0\0\0\0\x01".as_slice(), C2PA].concat()
    }

    /// A small gray JPEG with the camera's metadata and an ICC profile.
    fn camera_jpeg() -> Vec<u8> {
        let pixels: Vec<u8> = (0..16 * 16 * 3).map(|i| (i % 251) as u8).collect();
        let image = Image {
            pixels: &pixels,
            width: 16,
            height: 16,
            gray: false,
        };
        let plain = encode(&image, 90, &[]).unwrap();
        let mut segments = common::camera_jpeg_segments();
        segments.push(common::jpeg_segment(0xE2, ICC));
        common::jpeg_with_segments(&plain, &segments)
    }

    /// An 8 × 8 gray JPEG with no metadata.
    fn small_jpeg() -> Vec<u8> {
        let pixels = vec![128u8; 8 * 8 * 3];
        let image = Image {
            pixels: &pixels,
            width: 8,
            height: 8,
            gray: false,
        };
        encode(&image, 90, &[]).unwrap()
    }

    /// What stripping gives, for input that can be read.
    fn stripped_jpeg(input: &[u8], policy: MetadataPolicy) -> Option<Vec<u8>> {
        strip_jpeg(input, policy).unwrap()
    }

    fn stripped_png(input: &[u8], policy: MetadataPolicy) -> Option<Vec<u8>> {
        strip_png(input, policy).unwrap()
    }

    /// What blanking an HDR JPEG gives.
    fn blanked(input: &[u8], policy: MetadataPolicy) -> Option<Vec<u8>> {
        blank_metadata(input, policy).map(|blanked| blanked.bytes)
    }

    fn policy(remove_location: bool, keep_other: bool) -> MetadataPolicy {
        MetadataPolicy {
            remove_location,
            keep_other,
        }
    }

    /// Everything from the start of scan on: the compressed image.
    fn scan(jpeg: &[u8]) -> &[u8] {
        let at = jpeg.windows(2).position(|w| w == [0xFF, 0xDA]).unwrap();
        &jpeg[at..]
    }

    #[test]
    fn by_default_a_jpeg_keeps_only_its_orientation_and_color_profile() {
        let input = camera_jpeg();

        let output = stripped_jpeg(&input, MetadataPolicy::default()).unwrap();

        assert_eq!(common::exif_tags(&output), [exif::Tag::Orientation]);
        assert_eq!(common::exif_orientation(&output), Some(6));
        assert!(common::contains(&output, ICC));
        for gone in [&b"xap/1.0"[..], b"Photoshop", b"Acme", b"GPS"] {
            assert!(!common::contains(&output, gone));
        }
        assert_eq!(scan(&output), scan(&input));
    }

    #[test]
    fn keeping_location_keeps_the_gps_data_and_nothing_else() {
        let output = stripped_jpeg(&camera_jpeg(), policy(false, false)).unwrap();

        let tags = common::exif_tags(&output);
        assert!(common::has_gps_exif(&output));
        assert!(tags.contains(&exif::Tag::GPSLatitude));
        assert!(tags.contains(&exif::Tag::Orientation));
        assert!(!tags.contains(&exif::Tag::Make));
        assert!(!tags.contains(&exif::Tag::DateTimeOriginal));
        assert!(!common::contains(&output, b"xap/1.0"));
        assert_eq!(common::exif_orientation(&output), Some(6));
    }

    #[test]
    fn keeping_other_metadata_keeps_everything_but_the_location() {
        let output = stripped_jpeg(&camera_jpeg(), policy(true, true)).unwrap();

        let tags = common::exif_tags(&output);
        assert!(!common::has_gps_exif(&output));
        assert!(tags.contains(&exif::Tag::Make));
        assert!(tags.contains(&exif::Tag::DateTimeOriginal));
        assert_eq!(common::exif_orientation(&output), Some(6));
        // The XMP has a GPS position, so it goes.
        assert!(!common::contains(&output, b"GPS"));
        assert!(!common::contains(&output, b"xap/1.0"));
        assert!(common::contains(&output, b"Photoshop"));
        // The comment does not mention GPS, so it stays, as a PNG text chunk does.
        assert!(common::contains(&output, b"Shot on an Acme Camera"));
        // Not a trace of the coordinates is left: 1234/100 and 5678/100 seconds.
        assert!(!common::contains(&output, &1234u32.to_le_bytes()));
        assert!(!common::contains(&output, &5678u32.to_le_bytes()));
    }

    #[test]
    fn keeping_other_metadata_keeps_xmp_without_a_location() {
        let xmp = [
            b"http://ns.adobe.com/xap/1.0/\0".as_slice(),
            &common::xmp(false),
        ]
        .concat();
        let input = common::jpeg_with_segments(&small_jpeg(), &[common::jpeg_segment(0xE1, &xmp)]);

        assert_eq!(stripped_jpeg(&input, policy(true, true)), None);
        assert!(!common::contains(
            &stripped_jpeg(&input, MetadataPolicy::default()).unwrap(),
            b"xap/1.0"
        ));
    }

    #[test]
    fn keeping_everything_changes_nothing() {
        assert_eq!(stripped_jpeg(&camera_jpeg(), policy(false, true)), None);
    }

    #[test]
    fn an_upright_photo_keeps_no_exif_at_all() {
        let plain = small_jpeg();
        for orientation in [None, Some(1)] {
            let exif = [b"Exif\0\0".as_slice(), &common::camera_exif(orientation)].concat();
            let input = common::jpeg_with_segments(&plain, &[common::jpeg_segment(0xE1, &exif)]);

            let output = stripped_jpeg(&input, MetadataPolicy::default()).unwrap();

            assert_eq!(output, plain, "{orientation:?}");
        }
    }

    #[test]
    fn a_jpeg_with_no_metadata_is_left_alone() {
        let plain = small_jpeg();

        assert_eq!(stripped_jpeg(&plain, MetadataPolicy::default()), None);
    }

    /// A 4 × 4 PNG with the camera's metadata and every kind of color chunk (with stand-in data).
    fn camera_png() -> Vec<u8> {
        let plain = common::encode_rgba(4, 4, &[200; 4 * 4 * 4]);
        let mut chunks = common::camera_png_chunks();
        for name in [
            b"iCCP", b"sRGB", b"gAMA", b"cHRM", b"cICP", b"mDCV", b"cLLI",
        ] {
            chunks.push(common::png_chunk(name, b"color"));
        }
        common::png_with_chunks(&plain, &chunks)
    }

    /// The names of a PNG's chunks, in order.
    fn chunk_names(png: &[u8]) -> Vec<String> {
        let mut names = Vec::new();
        let mut at = 8;
        while at + 8 <= png.len() {
            let len = u32::from_be_bytes(png[at..at + 4].try_into().unwrap()) as usize;
            names.push(String::from_utf8_lossy(&png[at + 4..at + 8]).into_owned());
            at += 12 + len;
        }
        names
    }

    /// Decodes with the png crate, which checks every chunk's CRC.
    fn decodes(png: &[u8]) -> bool {
        let mut decoder = png::Decoder::new(std::io::Cursor::new(png));
        decoder.ignore_checksums(false);
        let Ok(mut reader) = decoder.read_info() else {
            return false;
        };
        let mut buf = vec![0; reader.output_buffer_size().unwrap()];
        reader.next_frame(&mut buf).is_ok() && reader.finish().is_ok()
    }

    #[test]
    fn by_default_a_png_keeps_only_its_orientation_and_color_chunks() {
        let output = stripped_png(&camera_png(), MetadataPolicy::default()).unwrap();

        assert_eq!(
            chunk_names(&output),
            [
                "IHDR", "eXIf", "iCCP", "sRGB", "gAMA", "cHRM", "cICP", "mDCV", "cLLI", "IDAT",
                "IEND"
            ]
        );
        assert_eq!(common::exif_tags(&output), [exif::Tag::Orientation]);
        assert_eq!(common::exif_orientation(&output), Some(6));
    }

    #[test]
    fn png_chunks_follow_each_setting() {
        let plain = common::encode_rgba(4, 4, &[200; 4 * 4 * 4]);
        let input = common::png_with_chunks(&plain, &common::camera_png_chunks());

        let location = stripped_png(&input, policy(false, false)).unwrap();
        assert!(decodes(&location));
        assert_eq!(chunk_names(&location), ["IHDR", "eXIf", "IDAT", "IEND"]);
        assert!(common::exif_tags(&location).contains(&exif::Tag::GPSLongitude));
        assert!(!common::exif_tags(&location).contains(&exif::Tag::Make));

        let other = stripped_png(&input, policy(true, true)).unwrap();
        assert!(decodes(&other));
        // The iTXt chunk is XMP with a GPS position.
        assert_eq!(
            chunk_names(&other),
            ["IHDR", "eXIf", "tEXt", "tIME", "IDAT", "IEND"]
        );
        assert!(!common::has_gps_exif(&other));
        assert!(common::exif_tags(&other).contains(&exif::Tag::Make));
        assert!(!common::contains(&other, b"GPS"));

        assert_eq!(stripped_png(&input, policy(false, true)), None);
    }

    #[test]
    fn xmp_without_a_location_stays_with_other_metadata() {
        let plain = common::encode_rgba(4, 4, &[200; 4 * 4 * 4]);
        let xmp = [
            b"XML:com.adobe.xmp\0\0\0\0\0".as_slice(),
            &common::xmp(false),
        ]
        .concat();
        let input = common::png_with_chunks(&plain, &[common::png_chunk(b"iTXt", &xmp)]);

        assert_eq!(stripped_png(&input, policy(true, true)), None);
        assert_eq!(
            stripped_png(&input, MetadataPolicy::default()).unwrap(),
            plain
        );
    }

    #[test]
    fn a_png_is_hdr_by_its_transfer_or_light_level_chunks() {
        let plain = common::encode_rgba(4, 4, &[200; 4 * 4 * 4]);
        let with = |chunk: Vec<u8>| common::png_with_chunks(&plain, &[chunk]);

        assert!(png_is_hdr(&with(common::cicp_chunk(16))));
        assert!(png_is_hdr(&with(common::cicp_chunk(18))));
        assert!(png_is_hdr(&with(common::png_chunk(b"mDCV", &[0; 24]))));
        assert!(png_is_hdr(&with(common::png_chunk(b"cLLI", &[0; 8]))));
        // sRGB transfer.
        assert!(!png_is_hdr(&with(common::cicp_chunk(13))));
        assert!(!png_is_hdr(&plain));
    }

    /// Reads a PNG with 20 000 iCCP chunks; returns how long it took.
    fn read_many_color_profile_chunks() -> std::time::Duration {
        let plain = common::encode_rgba(4, 4, &[200; 4 * 4 * 4]);
        let chunks = vec![common::png_chunk(b"iCCP", b"color"); 20_000];
        let input = common::png_with_chunks(&plain, &chunks);

        let start = std::time::Instant::now();
        assert!(!png_is_hdr(&input));
        start.elapsed()
    }

    #[test]
    fn many_color_profile_chunks_are_not_hdr() {
        read_many_color_profile_chunks();
    }

    /// The header is read once, not once for each iCCP chunk.
    #[test]
    #[ignore = "timing"]
    fn timing_many_color_profile_chunks_are_read_in_linear_time() {
        let elapsed = read_many_color_profile_chunks();
        assert!(elapsed < std::time::Duration::from_secs(1), "{elapsed:?}");
    }

    #[test]
    fn a_jpeg_is_hdr_when_it_carries_a_gain_map() {
        let plain = small_jpeg();
        let with = |marker, data: &[u8]| {
            common::jpeg_with_segments(&plain, &[common::jpeg_segment(marker, data)])
        };

        assert!(jpeg_is_hdr(&common::gain_map_jpeg(&plain, &plain)));
        assert!(jpeg_is_hdr(&with(0xE2, common::ISO_GAIN_MAP)));
        let hdrgm = br#"<x:xmpmeta xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/"/>"#;
        let hdrgm = [XMP_TAG, hdrgm].concat();
        assert!(jpeg_is_hdr(&with(0xE1, &hdrgm)));
        assert!(!jpeg_is_hdr(&common::jpeg_with_segments(
            &plain,
            &common::camera_jpeg_segments()
        )));
        assert!(!jpeg_is_hdr(&plain));
    }

    /// Cameras write a Multi-Picture Format index for their preview images too.
    #[test]
    fn a_multi_picture_index_alone_is_not_hdr() {
        let plain = small_jpeg();

        assert!(!jpeg_is_hdr(&common::preview_jpeg(&plain, &plain)));
    }

    /// ISO 21496-1 puts the full gain map metadata in the gain map image, after the primary.
    #[test]
    fn a_gain_map_is_found_in_any_image_of_the_file() {
        let plain = small_jpeg();
        let gain_map =
            common::jpeg_with_segments(&plain, &[common::jpeg_segment(0xE2, common::ISO_GAIN_MAP)]);

        assert!(jpeg_is_hdr(&[plain.clone(), gain_map].concat()));
    }

    /// TEM and RSTn have no length. They do not belong before the scan, but they do not hide
    /// the segments after them either.
    #[test]
    fn markers_without_a_length_before_the_scan_do_not_hide_metadata() {
        let input = camera_jpeg();
        let mut segments = vec![vec![0xFF, 0x01], vec![0xFF, 0xD3]];
        segments.extend(common::camera_jpeg_segments());
        let input = common::jpeg_with_segments(&input, &segments);

        let output = stripped_jpeg(&input, MetadataPolicy::default()).unwrap();

        assert_eq!(common::exif_tags(&output), [exif::Tag::Orientation]);
        assert!(!common::contains(&output, b"GPS"));
        assert_eq!(scan(&output), scan(&input));
    }

    #[test]
    fn a_jpeg_whose_segments_cannot_be_read_is_an_error_when_metadata_must_go() {
        // An APP1 segment whose length runs past the end of the file.
        let input = common::jpeg_with_segments(&small_jpeg(), &[vec![0xFF, 0xE1, 0xFF, 0xF0]]);

        assert!(strip_jpeg(&input, MetadataPolicy::default()).is_err());
        assert!(strip_jpeg(&input, policy(true, true)).is_err());
        assert_eq!(strip_jpeg(&input, policy(false, true)).unwrap(), None);
    }

    #[test]
    fn a_preview_after_the_image_goes_with_the_metadata() {
        let preview = common::jpeg_with_segments(&small_jpeg(), &common::camera_jpeg_segments());
        let input = common::preview_jpeg(&camera_jpeg(), &preview);

        let output = stripped_jpeg(&input, MetadataPolicy::default()).unwrap();

        assert_eq!(
            output,
            stripped_jpeg(&camera_jpeg(), MetadataPolicy::default()).unwrap()
        );
        assert!(output.ends_with(&[0xFF, 0xD9]));
        assert!(!common::contains(&output, b"MPF\0"));
        assert!(crate::jpeg::decode_jpeg(&output).is_ok());
    }

    /// An HDR JPEG keeps its gain map and every offset to it: only the location goes, where it
    /// is, so the file keeps its size.
    #[test]
    fn blanking_the_location_of_an_hdr_jpeg_keeps_every_other_byte() {
        let input = common::gain_map_jpeg(&camera_jpeg(), &small_jpeg());

        let output = blanked(&input, policy(true, true)).unwrap();

        assert_eq!(output.len(), input.len());
        assert!(!common::has_gps_exif(&output));
        assert_eq!(common::exif_orientation(&output), Some(6));
        assert!(common::exif_tags(&output).contains(&exif::Tag::Make));
        assert!(!common::contains(&output, b"38,43.2057N"));
        assert!(common::contains(&output, HDRGM_NAMESPACE));
        // Only the GPS values, the GPS IFD and the XMP GPS values changed.
        let changed = input.iter().zip(&output).filter(|(a, b)| a != b).count();
        assert!(changed > 0 && changed < 200, "{changed} bytes changed");
        assert!(jpeg_is_hdr(&output));
        assert_eq!(blanked(&output, policy(true, true)), None);
    }

    /// XMP GPS values in a layout the blanking does not read: then the whole packet is blanked,
    /// in place, so the file keeps its size and every offset.
    #[test]
    fn xmp_gps_values_in_any_layout_are_blanked() {
        for xmp in [
            &br#"<rdf:Description exif:GPSLatitude = "38,43.2057N" xmp:Rating="5"/>"#[..],
            br#"<rdf:Description><exif:GPSLatitude rdf:parseType="Literal">38,43.2057N</exif:GPSLatitude></rdf:Description>"#,
        ] {
            let app1 = common::jpeg_segment(0xE1, &[XMP_TAG, xmp].concat());
            let primary = common::jpeg_with_segments(&small_jpeg(), &[app1]);
            let input = common::gain_map_jpeg(&primary, &small_jpeg());

            let output = blanked(&input, policy(true, true)).unwrap();

            assert_eq!(output.len(), input.len());
            assert!(!common::contains(&output, b"38,43.2057N"), "{}", String::from_utf8_lossy(xmp));
            assert!(common::contains(&output, XMP_TAG));
            assert!(jpeg_is_hdr(&output));
        }
    }

    /// A long XMP packet split into two ExtendedXMP parts, in APP1 segments, between "GP" and
    /// "SLatitude": neither part holds the whole name. The parts are written last part first,
    /// as the standard allows.
    fn split_extended_xmp() -> Vec<Vec<u8>> {
        let packet = br#"<rdf:Description exif:GPSLatitude="38,43.2057N" xmp:Rating="5"/>"#;
        let split = find(packet, b"SLatitude").unwrap();
        let part = |offset: usize| {
            let end = if offset == 0 { split } else { packet.len() };
            let data = [
                XMP_EXTENSION_TAG,
                b"0123456789ABCDEF0123456789ABCDEF",
                &(packet.len() as u32).to_be_bytes(),
                &(offset as u32).to_be_bytes(),
                &packet[offset..end],
            ]
            .concat();
            common::jpeg_segment(0xE1, &data)
        };
        vec![part(split), part(0)]
    }

    #[test]
    fn a_gps_name_split_over_extended_xmp_parts_is_blanked_in_an_hdr_jpeg() {
        let primary = common::jpeg_with_segments(&small_jpeg(), &split_extended_xmp());
        let input = common::gain_map_jpeg(&primary, &small_jpeg());

        let output = blanked(&input, policy(true, true)).unwrap();

        assert_eq!(output.len(), input.len());
        assert!(!common::contains(&output, b"38,43.2057N"));
        assert!(jpeg_is_hdr(&output));
    }

    #[test]
    fn a_gps_name_split_over_extended_xmp_parts_goes_with_the_location() {
        let input = common::jpeg_with_segments(&small_jpeg(), &split_extended_xmp());

        assert_eq!(
            stripped_jpeg(&input, policy(true, true)).unwrap(),
            small_jpeg()
        );
    }

    /// A packet whose structure is out of order is blanked whole, without reading past it.
    #[test]
    fn an_xmp_packet_out_of_order_is_blanked_whole() {
        for xmp in [
            &br#"</rdf:RDF><rdf:RDF> hdrgm exif:GPSLatitude = "1""#[..],
            br#"<rdf:RDF><rdf:Description hdrgm:Version="1"><rdf:Description exif:GPSLatitude = "1"></rdf:RDF>"#,
        ] {
            let mut blanked = xmp.to_vec();
            blank_xmp_location(&mut blanked);
            assert!(blanked.iter().all(|&b| b == b' '), "{}", String::from_utf8_lossy(xmp));
        }
    }

    /// Values the blanking reads stay as they were, apart from the GPS ones.
    #[test]
    fn xmp_blanking_keeps_what_is_not_a_location() {
        let mut xmp = br#"<rdf:Description exif:GPSLatitude="38,43.2057N" xmp:Rating="5"><exif:GPSLongitude>9,8.1E</exif:GPSLongitude></rdf:Description>"#.to_vec();

        blank_xmp_location(&mut xmp);

        assert!(common::contains(&xmp, br#"xmp:Rating="5""#));
        assert!(!common::contains(&xmp, b"38,43"));
        assert!(!common::contains(&xmp, b"9,8.1E"));
    }

    #[test]
    fn an_entry_whose_value_field_runs_past_the_end_is_not_read() {
        let tiff = common::exif_with_short_last_entry();

        // Keeping the location rebuilds the block with the GPS IFD, which cannot be read whole.
        let Fate::Drop = filter_exif(&tiff, policy(false, false)) else {
            panic!("the GPS IFD cannot be read, so the block goes");
        };
    }

    #[test]
    fn values_that_entries_share_are_copied_once() {
        let tiff = common::exif_with_shared_gps_values(3, 100);

        let Fate::Replace(minimal) = filter_exif(&tiff, policy(false, false)) else {
            panic!("expected a rebuilt block");
        };

        assert!(minimal.len() < 300, "{} bytes", minimal.len());
        let read = exif::Reader::new().read_raw(minimal).unwrap();
        assert_eq!(read.fields().count(), 3);
    }

    /// 1000 entries pointing to the same 60 KB would rebuild to 60 MB.
    #[test]
    fn a_rebuilt_block_is_never_larger_than_the_limit() {
        let tiff = common::exif_with_shared_gps_values(1000, 60_000);

        let Fate::Drop = filter_exif(&tiff, policy(false, false)) else {
            panic!("the rebuilt block would be over the limit, so it goes");
        };
    }

    /// A compressed text chunk is inflated to look for GPS: zTXt, and iTXt with its compression
    /// flag set.
    #[test]
    fn compressed_png_text_goes_with_the_location_only_when_it_mentions_gps() {
        let plain = common::encode_rgba(4, 4, &[200; 4 * 4 * 4]);
        let ztxt = |text: &[u8]| {
            let z = miniz_oxide::deflate::compress_to_vec_zlib(text, 6);
            common::png_chunk(b"zTXt", &[b"Comment\0\0".as_slice(), &z].concat())
        };
        let itxt = |text: &[u8]| {
            let z = miniz_oxide::deflate::compress_to_vec_zlib(text, 6);
            common::png_chunk(b"iTXt", &[b"Comment\0\x01\0\0\0".as_slice(), &z].concat())
        };
        for chunk in [ztxt, itxt] {
            let without = common::png_with_chunks(&plain, &[chunk(b"Shot on an Acme Camera")]);
            let with = common::png_with_chunks(&plain, &[chunk(b"GPS 38,43.2N")]);

            assert_eq!(stripped_png(&without, policy(true, true)), None);
            assert_eq!(stripped_png(&with, policy(true, true)).unwrap(), plain);
        }
    }

    /// A compressed text chunk that does not inflate, or inflates past the limit (a zip bomb),
    /// may hold anything, so it goes with the location.
    #[test]
    fn compressed_png_text_that_cannot_be_read_goes_with_the_location() {
        let plain = common::encode_rgba(4, 4, &[200; 4 * 4 * 4]);
        let bomb = miniz_oxide::deflate::compress_to_vec_zlib(&vec![b'a'; 2 << 20], 6);
        for data in [b"not zlib".to_vec(), bomb] {
            let chunk = common::png_chunk(b"zTXt", &[b"Comment\0\0".as_slice(), &data].concat());
            let input = common::png_with_chunks(&plain, &[chunk]);

            assert_eq!(stripped_png(&input, policy(true, true)).unwrap(), plain);
        }
    }

    /// ImageMagick's "Raw profile type" chunks hold a profile as hex, where GPS cannot be seen.
    #[test]
    fn a_hex_encoded_raw_profile_goes_with_the_location() {
        let plain = common::encode_rgba(4, 4, &[200; 4 * 4 * 4]);
        let exif = [EXIF_TAG, &common::camera_exif(Some(6))].concat();
        let hex: String = exif.iter().map(|b| format!("{b:02x}")).collect();
        let text = format!("Raw profile type exif\0\nexif\n{:8}\n{hex}\n", exif.len());
        let input = common::png_with_chunks(&plain, &[common::png_chunk(b"tEXt", text.as_bytes())]);

        let output = stripped_png(&input, policy(true, true)).unwrap();

        assert_eq!(output, plain);
    }

    /// A Photoshop image resource block: each resource is 8BIM, an ID, an empty name and the
    /// data, padded to an even length.
    fn photoshop(resources: &[(u16, &[u8])]) -> Vec<u8> {
        let mut data = b"Photoshop 3.0\0".to_vec();
        for &(id, value) in resources {
            data.extend_from_slice(b"8BIM");
            data.extend_from_slice(&id.to_be_bytes());
            data.extend_from_slice(&[0, 0]);
            data.extend_from_slice(&(value.len() as u32).to_be_bytes());
            data.extend_from_slice(value);
            if value.len() % 2 == 1 {
                data.push(0);
            }
        }
        data
    }

    const IPTC: (u16, &[u8]) = (0x0404, b"\x1c\x02\x5a\0\x05Paris");

    #[test]
    fn photoshop_exif_and_xmp_resources_go_with_the_location() {
        let exif = common::camera_exif(Some(6));
        let xmp = common::xmp(true);
        for resource in [(0x0422, exif.as_slice()), (0x0424, xmp.as_slice())] {
            let app13 = common::jpeg_segment(0xED, &photoshop(&[IPTC, resource]));
            let input = common::jpeg_with_segments(&small_jpeg(), &[app13]);

            let output = stripped_jpeg(&input, policy(true, true)).unwrap();

            assert_eq!(output, small_jpeg(), "{:#06x}", resource.0);
        }
        // A block with no location stays.
        let iptc = common::jpeg_with_segments(
            &small_jpeg(),
            &[common::jpeg_segment(0xED, &photoshop(&[IPTC]))],
        );
        assert_eq!(stripped_jpeg(&iptc, policy(true, true)), None);
    }

    #[test]
    fn a_photoshop_block_that_cannot_be_read_goes_with_the_location() {
        let mut block = photoshop(&[IPTC]);
        // The resource's size runs past the end. The IPTC data has an even length: no padding.
        let size_at = block.len() - IPTC.1.len() - 4;
        block[size_at..size_at + 4].copy_from_slice(&1000u32.to_be_bytes());
        let input =
            common::jpeg_with_segments(&small_jpeg(), &[common::jpeg_segment(0xED, &block)]);

        assert_eq!(
            stripped_jpeg(&input, policy(true, true)).unwrap(),
            small_jpeg()
        );
        assert_eq!(stripped_jpeg(&input, policy(false, true)), None);
    }

    #[test]
    fn blanking_the_location_of_an_hdr_jpeg_reaches_photoshop_resources() {
        let xmp = common::xmp(true);
        let app13 = common::jpeg_segment(0xED, &photoshop(&[IPTC, (0x0424, &xmp)]));
        let primary = common::jpeg_with_segments(&small_jpeg(), &[app13]);
        let input = common::gain_map_jpeg(&primary, &small_jpeg());

        let output = blanked(&input, policy(true, true)).unwrap();

        assert_eq!(output.len(), input.len());
        assert!(!common::contains(&output, b"38,43.2057N"));
        assert!(common::contains(&output, IPTC.1));
        assert!(jpeg_is_hdr(&output));
    }

    /// An EXIF block (little-endian) with what tells which camera and when: in the first IFD
    /// the make, the model, orientation 6 and the date; in the EXIF IFD the capture date and
    /// the body's serial number and Apple's maker note; and the thumbnail's IFD, pointing to
    /// the thumbnail.
    fn identifying_exif() -> Vec<u8> {
        // (tag, type, count, value); values over four bytes go after the IFDs.
        type Entry = (u16, u16, u32, Vec<u8>);
        let ascii = |tag, text: &str| -> Entry {
            let value = [text.as_bytes(), b"\0"].concat();
            (tag, 2, value.len() as u32, value)
        };
        let long =
            |tag, value: usize| -> Entry { (tag, 4, 1, (value as u32).to_le_bytes().to_vec()) };
        let size = |entries: usize| 2 + 12 * entries + 4;
        let (first_at, exif_at) = (8, 8 + size(6));
        let thumbnail_ifd_at = exif_at + size(3);
        let data_at = thumbnail_ifd_at + size(2);
        let thumbnail = b"THUMBNAIL".as_slice();
        let ifds: [Vec<Entry>; 3] = [
            vec![
                ascii(0x010F, "Acme"),
                ascii(0x0110, "Phone X"),
                (0x0112, 3, 1, 6u16.to_le_bytes().to_vec()),
                ascii(0x0132, "2026:11:29 10:00:00"),
                ascii(0x013B, "Jane Doe"),
                long(0x8769, exif_at),
            ],
            vec![
                ascii(0x9003, "2026:11:29 10:00:00"),
                ascii(0xA431, "SN12345"),
                (
                    MAKER_NOTE,
                    7,
                    APPLE_MAKER_NOTE.len() as u32,
                    APPLE_MAKER_NOTE.to_vec(),
                ),
            ],
            vec![long(0x0201, data_at), long(0x0202, thumbnail.len())],
        ];
        let mut out = b"II\x2a\0".to_vec();
        out.extend_from_slice(&(first_at as u32).to_le_bytes());
        let mut data = thumbnail.to_vec();
        for (i, ifd) in ifds.iter().enumerate() {
            out.extend_from_slice(&(ifd.len() as u16).to_le_bytes());
            for (tag, kind, count, value) in ifd {
                out.extend_from_slice(&tag.to_le_bytes());
                out.extend_from_slice(&kind.to_le_bytes());
                out.extend_from_slice(&count.to_le_bytes());
                if value.len() <= 4 {
                    out.extend_from_slice(&[value.as_slice(), &[0; 4]].concat()[..4]);
                } else {
                    out.extend_from_slice(&((data_at + data.len()) as u32).to_le_bytes());
                    data.extend_from_slice(value);
                }
            }
            // The first IFD is followed by the thumbnail's.
            let next = if i == 0 { thumbnail_ifd_at } else { 0 };
            out.extend_from_slice(&(next as u32).to_le_bytes());
        }
        out.extend_from_slice(&data);
        out
    }

    /// The start of an iPhone's maker note, where iOS 14 to 17 put the gain map's headroom.
    const APPLE_MAKER_NOTE: &[u8] = b"Apple iOS\0\0\x01MM headroom";

    /// The XMP of an iPhone's gain map image, in Apple's gain map namespace.
    const APPLE_GAIN_MAP_XMP: &[u8] = br#"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description xmlns:HDRGainMap="http://ns.apple.com/HDRGainMap/1.0/" HDRGainMap:HDRGainMapVersion="65536"/></rdf:RDF></x:xmpmeta>"#;

    /// An iPhone HDR photo (iOS 14 to 17) keeps its maker note, which holds the gain map's
    /// headroom, as it keeps its XMP: without it the HDR is lost. The location still goes.
    #[test]
    fn an_apple_gain_map_jpeg_keeps_its_maker_note() {
        let exif = common::jpeg_segment(0xE1, &[EXIF_TAG, &identifying_exif()].concat());
        let mut segments = common::camera_jpeg_segments();
        segments.push(exif);
        let primary = common::jpeg_with_segments(&small_jpeg(), &segments);
        let gain_map = common::jpeg_with_segments(
            &small_jpeg(),
            &[common::jpeg_segment(
                0xE1,
                &[XMP_TAG, APPLE_GAIN_MAP_XMP].concat(),
            )],
        );
        let input = common::with_mpf(&primary, &[], &[&gain_map]);

        let output = blank_metadata(&input, MetadataPolicy::default()).unwrap();

        assert!(!output.flattened);
        assert_eq!(output.bytes.len(), input.len());
        assert!(common::contains(&output.bytes, APPLE_MAKER_NOTE));
        assert!(!common::has_gps_exif(&output.bytes));
        assert!(!common::contains(&output.bytes, b"SN12345"));
        assert!(jpeg_is_hdr(&output.bytes));
        // A JPEG that is not HDR loses it.
        let plain = stripped_jpeg(&primary, MetadataPolicy::default()).unwrap();
        assert!(!common::contains(&plain, APPLE_MAKER_NOTE));
    }

    /// An iPhone HDR photo whose EXIF cannot be read loses it whole, the maker note and its
    /// headroom with it: the image is reported as flattened.
    #[test]
    fn an_apple_gain_map_jpeg_whose_exif_cannot_be_read_is_flattened() {
        let exif = common::jpeg_segment(
            0xE1,
            &[EXIF_TAG, b"XX not a TIFF", APPLE_MAKER_NOTE].concat(),
        );
        let primary = common::jpeg_with_segments(&small_jpeg(), &[exif]);
        let gain_map = common::jpeg_with_segments(
            &small_jpeg(),
            &[common::jpeg_segment(
                0xE1,
                &[XMP_TAG, APPLE_GAIN_MAP_XMP].concat(),
            )],
        );
        let input = common::with_mpf(&primary, &[], &[&gain_map]);

        for policy in [MetadataPolicy::default(), policy(true, true)] {
            let output = blank_metadata(&input, policy).unwrap();

            assert!(!common::contains(&output.bytes, APPLE_MAKER_NOTE));
            assert!(output.flattened, "{policy:?}");
        }
    }

    /// The headroom is in the primary's maker note, so only the primary's EXIF being unreadable
    /// loses it: unreadable EXIF in the gain map image is zeroed, and the HDR stays.
    #[test]
    fn an_apple_gain_map_whose_own_exif_cannot_be_read_stays_hdr() {
        let exif = common::jpeg_segment(0xE1, &[EXIF_TAG, &identifying_exif()].concat());
        let primary = common::jpeg_with_segments(&small_jpeg(), &[exif]);
        let gain_map = common::jpeg_with_segments(
            &small_jpeg(),
            &[
                common::jpeg_segment(0xE1, &[EXIF_TAG, b"XX not a TIFF"].concat()),
                common::jpeg_segment(0xE1, &[XMP_TAG, APPLE_GAIN_MAP_XMP].concat()),
            ],
        );
        let input = common::with_mpf(&primary, &[], &[&gain_map]);

        for policy in [MetadataPolicy::default(), policy(true, true)] {
            let output = blank_metadata(&input, policy).unwrap();

            assert!(!output.flattened, "{policy:?}");
            assert!(common::contains(&output.bytes, APPLE_MAKER_NOTE));
            assert!(!common::contains(&output.bytes, b"not a TIFF"));
        }
    }

    /// With other metadata off, as by default, an HDR JPEG loses its other metadata too, zeroed
    /// where it is: EXIF values but the orientation and the structure, the thumbnail,
    /// Photoshop resources and comments. With other metadata kept, they stay.
    #[test]
    fn blanking_an_hdr_jpeg_zeroes_other_metadata_unless_it_is_kept() {
        let exif = common::jpeg_segment(0xE1, &[EXIF_TAG, &identifying_exif()].concat());
        let segments = [
            exif.clone(),
            common::jpeg_segment(0xED, &photoshop(&[IPTC])),
            common::jpeg_segment(0xFE, b"Shot on an Acme Camera"),
        ];
        let primary = common::jpeg_with_segments(&small_jpeg(), &segments);
        let gain_map = common::jpeg_with_segments(&small_jpeg(), &[exif]);
        let input = common::gain_map_jpeg(&primary, &gain_map);
        let identifying: [&[u8]; 9] = [
            APPLE_MAKER_NOTE,
            b"Acme",
            b"Phone X",
            b"2026:11:29",
            b"Jane Doe",
            b"SN12345",
            b"THUMBNAIL",
            b"Paris",
            b"Shot on",
        ];
        for text in identifying {
            assert!(common::contains(&input, text));
        }

        let output = blanked(&input, MetadataPolicy::default()).unwrap();

        assert_eq!(output.len(), input.len());
        for text in identifying {
            assert!(
                !common::contains(&output, text),
                "{}",
                String::from_utf8_lossy(text)
            );
        }
        assert_eq!(common::exif_orientation(&output), Some(6));
        assert!(jpeg_is_hdr(&output));
        let gain_map_at = input.len() - gain_map.len();
        assert!(crate::jpeg::decode_jpeg(&output[gain_map_at..]).is_ok());
        assert!(crate::jpeg::decode_jpeg(&output).is_ok());

        // Keeping other metadata: nothing here is a location, so nothing changes.
        assert_eq!(blanked(&input, policy(true, true)), None);
        assert_eq!(blanked(&input, policy(false, true)), None);
    }

    /// C2PA content credentials, other application segments that are not read and comments that
    /// mention GPS are zeroed where they are, in every image of the file, as in a JPEG that is
    /// not HDR. The gain map, the color profile and the index stay as they are.
    #[test]
    fn blanking_the_location_of_an_hdr_jpeg_zeroes_segments_that_may_hold_it() {
        let c2pa = c2pa_app11();
        let unread = [
            common::jpeg_segment(0xEB, &c2pa),
            common::jpeg_segment(0xE3, b"Acme\0 38,43.2N"),
            common::jpeg_segment(0xFE, b"GPS 38,43.2N"),
        ];
        let kept = [
            common::jpeg_segment(0xE2, ICC),
            common::jpeg_segment(0xFE, b"Shot on an Acme Camera"),
        ];
        let primary = common::jpeg_with_segments(&small_jpeg(), &[&unread[..], &kept].concat());
        let gain_map = common::jpeg_with_segments(
            &small_jpeg(),
            &[
                common::jpeg_segment(0xE2, common::ISO_GAIN_MAP),
                common::jpeg_segment(0xEB, &c2pa),
            ],
        );
        let input = common::gain_map_jpeg(&primary, &gain_map);

        let output = blanked(&input, policy(true, true)).unwrap();

        assert_eq!(output.len(), input.len());
        assert!(!common::contains(&output, b"38,43.2N"));
        assert!(!common::contains(&output, b"jumb"));
        for segment in &kept {
            assert!(common::contains(&output, segment));
        }
        let index = input.windows(4).position(|w| w == b"MPF\0").unwrap();
        assert_eq!(output[index..index + 86], input[index..index + 86]);
        assert!(jpeg_is_hdr(&output));
        // The gain map is where it was, and decodes.
        let gain_map_at = input.len() - gain_map.len();
        assert!(crate::jpeg::decode_jpeg(&output[gain_map_at..]).is_ok());
        assert!(crate::jpeg::decode_jpeg(&output).is_ok());
    }

    /// A listed image that cannot be read is zeroed, but when it is not the gain map, such as a
    /// preview the index lists as a thumbnail, the image stays HDR and is reported so.
    #[test]
    fn an_unreadable_preview_after_the_gain_map_keeps_the_hdr() {
        let primary = common::jpeg_with_segments(
            &camera_jpeg(),
            &[common::jpeg_segment(0xE1, &common::hdrgm_xmp())],
        );
        let gain_map = common::jpeg_with_segments(
            &small_jpeg(),
            &[common::jpeg_segment(0xE1, &common::hdrgm_xmp())],
        );
        let preview = common::jpeg_with_segments(&small_jpeg(), &[vec![0xFF, 0xE3, 0xFF, 0xF0]]);
        let input = common::with_typed_mpf(
            &primary,
            &[],
            &[(0, &gain_map), (common::MPF_LARGE_THUMBNAIL, &preview)],
        );

        let output = blank_metadata(&input, MetadataPolicy::default()).unwrap();

        assert!(!output.flattened);
        assert!(
            output.bytes[input.len() - preview.len()..]
                .iter()
                .all(|&b| b == 0)
        );
        assert!(jpeg_is_hdr(&output.bytes));
    }

    /// The gain map, with its own gain map metadata as Ultra HDR writes it, and an unreadable
    /// image, with none, in either order: only the gain map being unreadable loses the HDR.
    #[test]
    fn the_gain_map_is_told_by_what_it_is_not_where_it_is() {
        let primary = common::jpeg_with_segments(
            &camera_jpeg(),
            &[common::jpeg_segment(0xE1, &common::hdrgm_xmp())],
        );
        let gain_map = common::jpeg_with_segments(
            &small_jpeg(),
            &[common::jpeg_segment(0xE1, &common::hdrgm_xmp())],
        );
        let broken =
            |jpeg: &[u8]| common::jpeg_with_segments(jpeg, &[vec![0xFF, 0xE3, 0xFF, 0xF0]]);

        // An unreadable preview before an intact gain map.
        let input = common::with_mpf(&primary, &[], &[&broken(&small_jpeg()), &gain_map]);
        let output = blank_metadata(&input, MetadataPolicy::default()).unwrap();
        assert!(!output.flattened);
        assert!(jpeg_is_hdr(&output.bytes[input.len() - gain_map.len()..]));

        // An intact preview before an unreadable gain map.
        let input = common::with_mpf(&primary, &[], &[&small_jpeg(), &broken(&gain_map)]);
        let output = blank_metadata(&input, MetadataPolicy::default()).unwrap();
        assert!(output.flattened);
    }

    /// A gain map the index lists past the end of the file cannot be read, so its type code is
    /// all that tells what it is. A writer may give it a thumbnail's: the HDR primary keeps no
    /// intact gain map, so the image is reported as flattened, whatever the type code says.
    #[test]
    fn a_gain_map_listed_past_the_end_as_a_thumbnail_is_flattened() {
        let primary = common::jpeg_with_segments(
            &camera_jpeg(),
            &[common::jpeg_segment(0xE1, &common::hdrgm_xmp())],
        );
        let index = common::typed_mpf_index(&[
            (common::MPF_BASELINE_PRIMARY, primary.len() as u32, 0),
            (common::MPF_LARGE_THUMBNAIL, 1000, 1_000_000),
        ]);
        let input = common::jpeg_with_segments(&primary, &[common::jpeg_segment(0xE2, &index)]);

        let output = blank_metadata(&input, MetadataPolicy::default()).unwrap();

        assert!(output.flattened);
    }

    /// With no Multi-Picture Format index, only the primary's XMP marks the gain map appended
    /// after it (a GContainer). The gain map is not listed, so it is zeroed: the image is
    /// reported as flattened.
    #[test]
    fn an_hdr_jpeg_with_no_index_loses_its_appended_gain_map() {
        let primary = common::jpeg_with_segments(
            &camera_jpeg(),
            &[common::jpeg_segment(0xE1, &common::hdrgm_xmp())],
        );
        let input = [primary.clone(), small_jpeg()].concat();

        let output = blank_metadata(&input, MetadataPolicy::default()).unwrap();

        assert!(output.flattened);
        assert!(output.bytes[primary.len()..].iter().all(|&b| b == 0));
    }

    /// After the image, start-of-image markers that each begin a walk running to a bad segment
    /// at the end. Checks the result; returns how long the reads took.
    fn read_images_after_the_primary() -> std::time::Duration {
        let mut trailer = [0xFF, 0xD8, 0xFF, 0x01].repeat(100_000);
        trailer.extend_from_slice(&[0xFF, 0xE1, 0xFF, 0xFF]);
        let input = [small_jpeg(), trailer].concat();

        let start = std::time::Instant::now();
        assert!(!jpeg_is_hdr(&input));
        // Nothing after the image can be read, so all of it is zeroed.
        let blanked = blanked(&input, policy(true, true)).unwrap();
        let elapsed = start.elapsed();
        assert!(blanked[small_jpeg().len()..].iter().all(|&b| b == 0));
        elapsed
    }

    #[test]
    fn what_follows_the_primary_image_is_zeroed_when_unreadable() {
        read_images_after_the_primary();
    }

    /// Every walk restarting just after the last one would take minutes.
    #[test]
    #[ignore = "timing"]
    fn timing_images_after_the_primary_are_found_in_linear_time() {
        let elapsed = read_images_after_the_primary();
        assert!(elapsed < std::time::Duration::from_secs(1), "{elapsed:?}");
    }

    /// C2PA content credentials (APP11 JUMBF boxes) and other application segments can hold a
    /// location in any form, so they go with it, other metadata kept or not.
    #[test]
    fn segments_that_may_hold_a_location_go_with_it() {
        let c2pa = c2pa_app11();
        for segment in [
            common::jpeg_segment(0xEB, &c2pa),
            common::jpeg_segment(0xE3, b"Acme\0 38,43.2N"),
        ] {
            let input = common::jpeg_with_segments(&small_jpeg(), std::slice::from_ref(&segment));

            assert_eq!(
                stripped_jpeg(&input, policy(true, true)).unwrap(),
                small_jpeg(),
                "{:#04x}",
                segment[1]
            );
            assert_eq!(stripped_jpeg(&input, policy(false, true)), None);
        }
    }

    /// A comment stays with other metadata unless it mentions GPS, as a PNG text chunk does.
    #[test]
    fn a_comment_stays_with_other_metadata_unless_it_mentions_gps() {
        let with = |comment: &[u8]| {
            common::jpeg_with_segments(&small_jpeg(), &[common::jpeg_segment(0xFE, comment)])
        };
        let plain = with(b"Shot on an Acme Camera");
        let gps = with(b"GPS 38,43.2N");

        assert_eq!(stripped_jpeg(&plain, policy(true, true)), None);
        assert_eq!(
            stripped_jpeg(&gps, policy(true, true)).unwrap(),
            small_jpeg()
        );
        for input in [&plain, &gps] {
            assert_eq!(
                stripped_jpeg(input, MetadataPolicy::default()).unwrap(),
                small_jpeg()
            );
        }
    }

    #[test]
    fn png_content_credentials_go_with_the_location() {
        let plain = common::encode_rgba(4, 4, &[200; 4 * 4 * 4]);
        let input = common::png_with_chunks(&plain, &[common::png_chunk(b"caBX", C2PA)]);

        assert_eq!(stripped_png(&input, policy(true, true)).unwrap(), plain);
        assert_eq!(stripped_png(&input, policy(false, true)), None);
    }

    #[test]
    fn a_png_that_is_too_short_for_a_signature_is_an_error() {
        assert!(strip_png(b"\x89PN", MetadataPolicy::default()).is_err());
    }
}
