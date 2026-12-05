//! The container of a gain map JPEG (#171): the primary (SDR base) image, then the gain map
//! image, which the primary's Multi-Picture Format index lists. Split into its two images, each
//! can be re-encoded on its own; rebuilt, the index gets the new sizes and offsets, and the
//! primary's XMP `Item:Length` (Ultra HDR's container directory) the gain map's new length.
//!
//! No encoder here: this module only reads and writes the container. A child of
//! [`crate::metadata`], so it reads JPEG structure the one way the rest of the engine does.

use std::ops::Range;

use super::{
    APPLE_GAIN_MAP_NAMESPACE, EXIF_TAG, HDRGM_NAMESPACE, Jpeg, MP_ENTRY, MP_ENTRY_OFFSET_AT,
    MP_ENTRY_SIZE, MP_ENTRY_SIZE_AT, MPF_TAG, MpfEntry, PHOTOSHOP_TAG, Piece, Segment, Tiff,
    contains, mpf_entries, walk_jpeg,
};

/// Which gain map metadata a file carries, as [`crate::metadata`] detects it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Variant {
    /// ISO 21496-1: a version-only APP2 segment on the primary, the parameters in the gain
    /// map's APP2.
    Iso,
    /// Ultra HDR or Adobe: XMP in the hdrgm namespace on the gain map, and on the primary the
    /// container directory with the gain map's `Item:Length`. A file with ISO 21496-1 segments
    /// too is this variant.
    UltraHdr,
    /// Apple (iOS 14 to 17): XMP in Apple's gain map namespace on the gain map, the headroom in
    /// the primary's EXIF maker note.
    Apple,
}

/// A gain map JPEG split into its images. The slices borrow from the file.
pub(crate) struct GainMapJpeg<'a> {
    /// The primary image, from its start of image to its end of image.
    pub base: &'a [u8],
    /// The gain map image: the rest of the file.
    pub gain_map: &'a [u8],
    pub variant: Variant,
    /// The primary's application segments and comments, in file order, to copy into its
    /// re-encode: all but JFIF (APP0) and Adobe's color transform (APP14), which the encoder
    /// writes for the new data. The Multi-Picture Format index is among them.
    pub base_markers: Vec<(u8, Vec<u8>)>,
    /// The same for the gain map image.
    pub gain_map_markers: Vec<(u8, Vec<u8>)>,
    /// The size and number of channels of the primary and of the gain map, for [`rebuild`]'s
    /// check.
    frames: [Frame; 2],
    /// The primary's `Item:Length`, when it has a gain map item: the gain map's length.
    item_length: Option<usize>,
}

/// An image's size and number of channels, from its frame header.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Frame {
    width: u16,
    height: u16,
    channels: u8,
}

/// Splits a gain map JPEG into its primary and gain map images. None when the file is not
/// exactly that: the primary cannot be read, its index does not list exactly one other image
/// right after it and running to the end of the file, the gain map cannot be read, it has an
/// index of its own, no gain map metadata is found, or the primary's `Item:Length` does not
/// match the gain map.
pub(crate) fn split(input: &[u8]) -> Option<GainMapJpeg<'_>> {
    let primary = walk_jpeg(input)?;
    let base = primary.whole;
    let [MpfEntry { start, size, .. }] = mpf_entries(input, &primary)[..] else {
        return None;
    };
    if start != base.len() || start.checked_add(size)? != input.len() {
        return None;
    }
    let gain_map = &input[start..];
    let image = walk_jpeg(gain_map).filter(|image| image.trailer.is_empty())?;
    if image
        .segments()
        .any(|(m, d)| matches!(Segment::of(m, d), Segment::Index))
    {
        return None;
    }
    let variant = variant(&primary, &image)?;
    let item_length = match gain_map_item(&primary) {
        Lookup::Absent => None,
        Lookup::Found(item) => Some(item.length),
        Lookup::Unsure => return None,
    };
    if item_length.is_some_and(|length| length != gain_map.len()) {
        return None;
    }
    Some(GainMapJpeg {
        base,
        gain_map,
        variant,
        base_markers: markers(&primary),
        gain_map_markers: markers(&image),
        frames: [frame(&primary)?, frame(&image)?],
        item_length,
    })
}

impl GainMapJpeg<'_> {
    /// The gain map image's number of pixels, for the time its re-encode takes.
    pub fn gain_map_pixels(&self) -> u64 {
        let Frame { width, height, .. } = self.frames[1];
        u64::from(width) * u64::from(height)
    }
}

/// Puts `base` and `gain_map`, each a whole JPEG with the markers of `original`'s images, back
/// together: the primary's index gets the new sizes and offsets, and its `Item:Length` the
/// gain map's new length. None when the parts cannot be read, the index cannot be rewritten, or
/// the output does not split again into the same variant, with images of the same size and
/// number of channels as `original`'s, and with an `Item:Length`, the gain map's, when
/// `original` has one.
pub(crate) fn rebuild(base: &[u8], gain_map: &[u8], original: &GainMapJpeg<'_>) -> Option<Vec<u8>> {
    let mut output = with_item_length(base, gain_map.len())?;
    set_index(&mut output, gain_map.len())?;
    output.extend_from_slice(gain_map);
    let again = split(&output)?;
    let same = again.variant == original.variant
        && again.frames == original.frames
        && again.item_length.is_some() == original.item_length.is_some();
    same.then_some(output)
}

/// The variant of the gain map metadata in the two images; None when there is none.
fn variant(primary: &Jpeg<'_>, gain_map: &Jpeg<'_>) -> Option<Variant> {
    let segments = || primary.segments().chain(gain_map.segments());
    let xmp_has = |namespace: &[u8]| {
        segments().any(|(marker, data)| {
            matches!(Segment::of(marker, data), Segment::Xmp | Segment::XmpPart)
                && contains(data, namespace)
        })
    };
    if xmp_has(APPLE_GAIN_MAP_NAMESPACE) {
        Some(Variant::Apple)
    } else if xmp_has(HDRGM_NAMESPACE) {
        Some(Variant::UltraHdr)
    } else if segments().any(|(m, d)| matches!(Segment::of(m, d), Segment::GainMap)) {
        Some(Variant::Iso)
    } else {
        None
    }
}

/// The segments to copy into an image's re-encode ([`GainMapJpeg::base_markers`]). A segment
/// that [`super::blank_metadata`] zeroed whole is left out too: EXIF, Photoshop resources, a
/// comment or an application segment that is not read, with nothing but zeros after its tag.
fn markers(jpeg: &Jpeg<'_>) -> Vec<(u8, Vec<u8>)> {
    jpeg.segments()
        .filter(|&(marker, data)| {
            let zeroed = |tag: &[u8]| data[tag.len()..].iter().all(|&b| b == 0);
            match Segment::of(marker, data) {
                Segment::Jfif | Segment::Adobe | Segment::NotMetadata => false,
                Segment::Exif => !zeroed(EXIF_TAG),
                Segment::Photoshop => !zeroed(PHOTOSHOP_TAG),
                Segment::Comment | Segment::Unread => !zeroed(&[]),
                _ => true,
            }
        })
        .map(|(marker, data)| (marker, data.to_vec()))
        .collect()
}

/// The namespace of the container directory's item attributes.
const ITEM_NAMESPACE: &[u8] = b"http://ns.google.com/photos/1.0/container/item/";

/// What a look for the gain map item finds.
enum Lookup<T> {
    /// There is no gain map item.
    Absent,
    /// The one gain map item.
    Found(T),
    /// Whether there is one, or where, cannot be told for sure.
    Unsure,
}

/// The container directory's gain map item in an XMP packet: where its `Item:Length` value is
/// in the packet, and the value. The item is the element with an `Item:Semantic` attribute (by
/// that whole name) of `GainMap`; XML allows white space around `=` and either quote around the
/// value. Absent when there is no such item and the packet does not use the item namespace.
/// Unsure when the value cannot be found for sure: an `Item:Semantic` that is not an attribute,
/// two gain map items, no `Item:Length` attribute of digits on the item, or the namespace with
/// no item found, as when the attributes have another prefix.
fn item_length(xmp: &[u8]) -> Lookup<(Range<usize>, usize)> {
    const SEMANTIC: &[u8] = b"Item:Semantic";
    let mut item = None;
    let mut from = 0;
    while let Some(at) = super::find(&xmp[from..], SEMANTIC).map(|i| from + i) {
        from = at + SEMANTIC.len();
        if !starts_name(xmp, at) {
            continue; // An end tag, read with its start tag, or a longer name.
        }
        let Some(value) = attribute_value(xmp, from) else {
            return Lookup::Unsure;
        };
        if &xmp[value] == b"GainMap" {
            if item.is_some() {
                return Lookup::Unsure;
            }
            item = Some(at);
        }
    }
    match item {
        Some(at) => length_on_item(xmp, at).map_or(Lookup::Unsure, Lookup::Found),
        None if contains(xmp, ITEM_NAMESPACE) => Lookup::Unsure,
        None => Lookup::Absent,
    }
}

/// The `Item:Length` attribute of the element that has the attribute name at `at` in `xmp`:
/// where its value is, and the value. None when it has none of digits.
fn length_on_item(xmp: &[u8], at: usize) -> Option<(Range<usize>, usize)> {
    const LENGTH: &[u8] = b"Item:Length";
    let start = xmp[..at].iter().rposition(|&b| b == b'<')?;
    let end = at + xmp[at..].iter().position(|&b| b == b'>')?;
    let mut name = start;
    loop {
        name += super::find(&xmp[name..end], LENGTH)?;
        if starts_name(xmp, name) {
            break;
        }
        name += LENGTH.len();
    }
    let value = attribute_value(&xmp[..end], name + LENGTH.len())?;
    let digits = &xmp[value.clone()];
    if digits.is_empty() || !digits.iter().all(u8::is_ascii_digit) {
        return None;
    }
    let length = std::str::from_utf8(digits).ok()?.parse().ok()?;
    Some((value, length))
}

/// Whether a name starts at `at` in `text`: after white space or `<`, not inside a longer name
/// or after the `/` of an end tag.
fn starts_name(text: &[u8], at: usize) -> bool {
    at.checked_sub(1)
        .is_some_and(|before| text[before].is_ascii_whitespace() || text[before] == b'<')
}

/// Where the value of the XML attribute whose name ends at `at` is in `text`: after white
/// space, `=`, white space, and a single or double quote, up to the same quote. None when the
/// name is not followed so, as when it names an element.
fn attribute_value(text: &[u8], at: usize) -> Option<Range<usize>> {
    let skip = |at: usize| {
        at + text[at..]
            .iter()
            .take_while(|b| b.is_ascii_whitespace())
            .count()
    };
    let at = skip(at);
    if text.get(at) != Some(&b'=') {
        return None;
    }
    let at = skip(at + 1);
    let quote = *text.get(at).filter(|&&q| q == b'"' || q == b'\'')?;
    let len = text[at + 1..].iter().position(|&b| b == quote)?;
    Some(at + 1..at + 1 + len)
}

/// The gain map item of the primary's XMP ([`item_length`]).
struct GainMapItem<'a> {
    /// The data of the XMP segment it is in.
    segment: &'a [u8],
    /// Where the `Item:Length` value is in `segment`.
    value: Range<usize>,
    /// The value.
    length: usize,
}

/// The gain map item of the primary's XMP packet. Absent when no packet has one; Unsure when
/// one cannot be read, more than one has one, or the primary has extended XMP, where the item
/// could be and could not be rewritten in place.
fn gain_map_item<'a>(primary: &Jpeg<'a>) -> Lookup<GainMapItem<'a>> {
    let mut found = Lookup::Absent;
    for (marker, data) in primary.segments() {
        match Segment::of(marker, data) {
            Segment::XmpPart => return Lookup::Unsure,
            Segment::Xmp => {}
            _ => continue,
        }
        match item_length(data) {
            Lookup::Absent => {}
            Lookup::Unsure => return Lookup::Unsure,
            Lookup::Found((value, length)) => {
                if matches!(found, Lookup::Found(_)) {
                    return Lookup::Unsure;
                }
                found = Lookup::Found(GainMapItem {
                    segment: data,
                    value,
                    length,
                });
            }
        }
    }
    found
}

/// `base` with its gain map item's `Item:Length` set to `length`, when it has one.
fn with_item_length(base: &[u8], length: usize) -> Option<Vec<u8>> {
    let jpeg = walk_jpeg(base).filter(|jpeg| jpeg.trailer.is_empty())?;
    let item = match gain_map_item(&jpeg) {
        Lookup::Absent => return Some(base.to_vec()),
        Lookup::Found(item) => item,
        Lookup::Unsure => return None,
    };
    let mut output = Vec::with_capacity(base.len() + 8);
    for piece in &jpeg.pieces {
        match *piece {
            Piece::Raw(raw) => output.extend_from_slice(raw),
            Piece::Segment { marker, data } => {
                let patched;
                let data = if std::ptr::eq(data, item.segment) {
                    let digits = length.to_string();
                    let range = &item.value;
                    patched =
                        [&data[..range.start], digits.as_bytes(), &data[range.end..]].concat();
                    &patched[..]
                } else {
                    data
                };
                let len = u16::try_from(data.len() + 2).ok()?;
                output.extend_from_slice(&[0xFF, marker]);
                output.extend_from_slice(&len.to_be_bytes());
                output.extend_from_slice(data);
            }
        }
    }
    Some(output)
}

/// Rewrites the Multi-Picture Format index of `base`, the whole primary image, for a gain map
/// of `gain_map_length` bytes right after it: the primary's size, and the gain map's size and
/// offset. None when the primary has no index, it cannot be read, it does not list exactly two
/// images, or a value does not fit.
fn set_index(base: &mut [u8], gain_map_length: usize) -> Option<()> {
    let (header_at, entry, big_endian) = {
        let jpeg = walk_jpeg(base)?;
        let mut indexes = jpeg
            .segments()
            .filter(|&(marker, data)| matches!(Segment::of(marker, data), Segment::Index));
        let index = &indexes.next()?.1[MPF_TAG.len()..];
        if indexes.next().is_some() {
            return None;
        }
        let tiff = Tiff::new(index)?;
        let entry = tiff.find(MP_ENTRY)?;
        let header_at = index.as_ptr() as usize - base.as_ptr() as usize;
        (header_at, entry, tiff.big_endian)
    };
    if entry.size != 2 * MP_ENTRY_SIZE {
        return None;
    }
    let gain_map_entry = entry.value_at + MP_ENTRY_SIZE;
    let fields = [
        (entry.value_at + MP_ENTRY_SIZE_AT, base.len()),
        (gain_map_entry + MP_ENTRY_SIZE_AT, gain_map_length),
        (
            gain_map_entry + MP_ENTRY_OFFSET_AT,
            base.len().checked_sub(header_at)?,
        ),
    ];
    for (at, value) in fields {
        let value = u32::try_from(value).ok()?;
        let bytes = if big_endian {
            value.to_be_bytes()
        } else {
            value.to_le_bytes()
        };
        base[header_at + at..header_at + at + 4].copy_from_slice(&bytes);
    }
    Some(())
}

/// An image's [`Frame`].
fn frame(jpeg: &Jpeg<'_>) -> Option<Frame> {
    let (_, header) = jpeg.segments().find(|&(marker, _)| {
        matches!(marker, 0xC0..=0xCF) && !matches!(marker, 0xC4 | 0xC8 | 0xCC)
    })?;
    let [_, h0, h1, w0, w1, channels, ..] = *header else {
        return None;
    };
    Some(Frame {
        width: u16::from_be_bytes([w0, w1]),
        height: u16::from_be_bytes([h0, h1]),
        channels,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::jpeg_encode::{Image, hooks};
    use crate::metadata::XMP_TAG;
    use crate::test_common as common;

    /// A `width` × `height` JPEG, gray when `gray`, from the engine's encoder, holding the
    /// encoder hooks' lock so tests that count encodes do not see it.
    fn jpeg(width: u32, height: u32, gray: bool, markers: &[(u8, Vec<u8>)]) -> Vec<u8> {
        let channels = if gray { 1 } else { 3 };
        let pixels: Vec<u8> = (0..width * height * channels)
            .map(|i| (i * 7 % 251) as u8)
            .collect();
        let image = Image {
            pixels: &pixels,
            width,
            height,
            gray,
        };
        let _lock = hooks::LOCK.lock().unwrap_or_else(|e| e.into_inner());
        crate::jpeg_encode::encode(
            &image,
            90,
            markers,
            crate::jpeg_encode::JpegEncoder::Jpegli,
            &crate::budget::Deadline::new(None),
        )
        .unwrap()
    }

    use common::{
        ultra_hdr_container_xmp as container_xmp, ultra_hdr_gain_map_xmp as gain_map_hdrgm_xmp,
    };

    /// A gray Ultra HDR gain map image, `width` × `height`.
    fn ultra_hdr_gain_map(width: u32, height: u32) -> Vec<u8> {
        jpeg(width, height, true, &[(0xE1, gain_map_hdrgm_xmp())])
    }

    /// An Ultra HDR file: a 32 × 32 primary with the container XMP and an index, then
    /// `gain_map`.
    fn ultra_hdr(gain_map: &[u8]) -> Vec<u8> {
        let primary = jpeg(32, 32, false, &[]);
        let xmp = common::jpeg_segment(0xE1, &container_xmp(gain_map.len()));
        common::with_mpf(&primary, &[xmp], &[gain_map])
    }

    #[test]
    fn splitting_and_rebuilding_an_unchanged_file_gives_the_same_bytes() {
        let input = ultra_hdr(&ultra_hdr_gain_map(16, 16));

        let split = split(&input).unwrap();
        let output = rebuild(split.base, split.gain_map, &split).unwrap();

        assert_eq!(split.variant, Variant::UltraHdr);
        assert!(output == input);
    }

    /// Where the index says the gain map is, read with the metadata policy's reader:
    /// (start, size).
    fn listed(file: &[u8]) -> Vec<(usize, usize)> {
        let primary = walk_jpeg(file).unwrap();
        mpf_entries(file, &primary)
            .into_iter()
            .map(|e| (e.start, e.size))
            .collect()
    }

    /// The primary's size as its index gives it (the first entry).
    fn listed_primary_size(file: &[u8]) -> u32 {
        let at = super::super::find(file, b"MPF\0").unwrap() + 4;
        // The index's entries start after its header (8), the IFD (2 + 3 × 12 + 4) and are
        // big-endian here: attributes, then the size.
        let entries = at + 8 + 2 + 3 * 12 + 4;
        u32::from_be_bytes(file[entries + 4..entries + 8].try_into().unwrap())
    }

    /// A gain map is re-encoded to one whose length has more digits: the index and
    /// `Item:Length` follow, and the primary grows with them.
    #[test]
    fn a_new_gain_map_length_is_written_to_the_index_and_item_length() {
        let small = ultra_hdr_gain_map(8, 8);
        let large = jpeg(
            8,
            8,
            true,
            &[(0xE1, gain_map_hdrgm_xmp()), (0xFE, vec![b'x'; 20_000])],
        );
        assert!(small.len() < 10_000 && large.len() >= 10_000);
        let input = ultra_hdr(&small);
        let split = split(&input).unwrap();

        let output = rebuild(split.base, &large, &split).unwrap();

        let base_len = output.len() - large.len();
        let digits = |n: usize| n.to_string().len();
        assert_eq!(
            base_len,
            split.base.len() + digits(large.len()) - digits(small.len())
        );
        assert!(output.ends_with(&large));
        assert_eq!(listed(&output), vec![(base_len, large.len())]);
        assert_eq!(listed_primary_size(&output) as usize, base_len);
        let length = format!("Item:Length=\"{}\"", large.len());
        assert!(common::contains(&output[..base_len], length.as_bytes()));
        assert!(!common::contains(
            &output,
            format!("\"{}\"", small.len()).as_bytes()
        ));
    }

    /// A new primary of another size moves the gain map: the index follows.
    #[test]
    fn a_new_primary_length_moves_the_gain_map_offset() {
        let gain_map = ultra_hdr_gain_map(16, 16);
        let input = ultra_hdr(&gain_map);
        let split = split(&input).unwrap();
        let base =
            common::jpeg_with_segments(split.base, &[common::jpeg_segment(0xFE, &[b'c'; 3000])]);

        let output = rebuild(&base, &gain_map, &split).unwrap();

        assert_eq!(output.len(), base.len() + gain_map.len());
        assert_eq!(listed(&output), vec![(base.len(), gain_map.len())]);
        assert_eq!(listed_primary_size(&output) as usize, base.len());
    }

    #[test]
    fn a_truncated_or_inconsistent_file_does_not_split() {
        let gain_map = ultra_hdr_gain_map(16, 16);
        let input = ultra_hdr(&gain_map);
        let primary = jpeg(32, 32, false, &[]);
        let xmp = |length| common::jpeg_segment(0xE1, &container_xmp(length));
        let preview = jpeg(8, 8, false, &[]);

        // Cut in the gain map, and in the primary.
        assert!(split(&input[..input.len() - 10]).is_none());
        assert!(split(&input[..input.len() / 3]).is_none());
        // Bytes after the gain map.
        assert!(split(&[input.as_slice(), b"trailer"].concat()).is_none());
        // An Item:Length that is not the gain map's.
        let wrong = common::with_mpf(&primary, &[xmp(gain_map.len() + 1)], &[&gain_map]);
        assert!(split(&wrong).is_none());
        // A third image, and no index at all.
        let three = common::with_mpf(&primary, &[xmp(gain_map.len())], &[&gain_map, &preview]);
        assert!(split(&three).is_none());
        let unlisted = [
            common::jpeg_with_segments(&primary, &[xmp(gain_map.len())]),
            gain_map,
        ]
        .concat();
        assert!(split(&unlisted).is_none());
        // A camera preview: an index, but no gain map metadata.
        assert!(split(&common::preview_jpeg(&primary, &preview)).is_none());
    }

    /// An Ultra HDR file whose container XMP is `container_xmp(length)` with `edit` applied to
    /// its text: another way to write the same attributes.
    fn ultra_hdr_with(gain_map: &[u8], edit: impl Fn(String) -> String) -> Vec<u8> {
        let primary = jpeg(32, 32, false, &[]);
        let xmp = container_xmp(gain_map.len());
        let text = edit(String::from_utf8(xmp[XMP_TAG.len()..].to_vec()).unwrap());
        let xmp = common::jpeg_segment(0xE1, &[XMP_TAG, text.as_bytes()].concat());
        common::with_mpf(&primary, &[xmp], &[gain_map])
    }

    /// XMP allows single quotes around a value and white space around `=`: the gain map's
    /// `Item:Length` is found and rewritten in either form.
    #[test]
    fn item_length_in_single_quotes_or_with_spaces_is_rewritten() {
        let small = ultra_hdr_gain_map(8, 8);
        let large = jpeg(
            8,
            8,
            true,
            &[(0xE1, gain_map_hdrgm_xmp()), (0xFE, vec![b'x'; 20_000])],
        );
        let length = |n: usize| format!("Item:Length=\"{n}\"");
        let single_quotes = |s: &str| s.replace('"', "'");
        let spaces = |s: &str| s.replace("=\"", " =\n\t\"");
        for (form, write) in [
            ("single quotes", &single_quotes as &dyn Fn(&str) -> String),
            ("spaces", &spaces),
        ] {
            let input = ultra_hdr_with(&small, |text| {
                let semantic = "Item:Semantic=\"GainMap\"";
                text.replace(semantic, &write(semantic))
                    .replace(&length(small.len()), &write(&length(small.len())))
            });
            let split = split(&input).unwrap_or_else(|| panic!("{form}: does not split"));

            let output = rebuild(split.base, &large, &split).unwrap();

            let base = &output[..output.len() - large.len()];
            assert!(
                common::contains(base, write(&length(large.len())).as_bytes()),
                "{form}: the new length is not written"
            );
            assert!(
                !common::contains(base, write(&length(small.len())).as_bytes()),
                "{form}"
            );
        }
    }

    /// An `Item:Length` that cannot be found for sure is not left stale in a smaller file: the
    /// file does not split, so the caller blanks it in place. The container directory in
    /// extended XMP, the gain map item's attributes written as elements, two gain map items.
    #[test]
    fn a_directory_whose_item_length_cannot_be_found_for_sure_does_not_split() {
        let gain_map = ultra_hdr_gain_map(16, 16);
        let primary = jpeg(32, 32, false, &[]);
        let main = br#"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description xmlns:xmpNote="http://ns.adobe.com/xmp/note/" xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/" hdrgm:Version="1.0" xmpNote:HasExtendedXMP="0123456789ABCDEF0123456789ABCDEF"/></rdf:RDF></x:xmpmeta>"#;
        let directory = &container_xmp(gain_map.len())[XMP_TAG.len()..];
        let total = u32::try_from(directory.len()).unwrap().to_be_bytes();
        let part = [
            b"http://ns.adobe.com/xmp/extension/\0".as_slice(),
            b"0123456789ABCDEF0123456789ABCDEF",
            &total,
            &[0; 4],
            directory,
        ]
        .concat();
        let extended = common::with_mpf(
            &primary,
            &[
                common::jpeg_segment(0xE1, &[XMP_TAG, main].concat()),
                common::jpeg_segment(0xE1, &part),
            ],
            &[&gain_map],
        );
        let elements = ultra_hdr_with(&gain_map, |text| {
            text.replace(
                "Item:Semantic=\"GainMap\"",
                "><Item:Semantic>GainMap</Item:Semantic></Container:Item",
            )
        });
        let two = ultra_hdr_with(&gain_map, |text| {
            text.replace(
                "Item:Semantic=\"Primary\"",
                "Item:Semantic='GainMap' Item:Length='1'",
            )
        });

        assert!(split(&extended).is_none(), "extended XMP");
        assert!(split(&elements).is_none(), "elements");
        assert!(split(&two).is_none(), "two gain map items");
    }

    /// Only a whole `Item:Semantic` or `Item:Length` name counts: an attribute whose name ends
    /// in one, as `XItem:Semantic`, is another attribute.
    #[test]
    fn an_attribute_name_that_ends_in_an_item_name_is_not_the_item() {
        let gain_map = ultra_hdr_gain_map(16, 16);
        let input = ultra_hdr_with(&gain_map, |text| {
            text.replace(
                "Item:Mime=",
                "XItem:Semantic=\"GainMap\" XItem:Length=\"1\" Item:Mime=",
            )
        });

        let split = split(&input).expect("does not split");

        assert_eq!(split.item_length, Some(gain_map.len()));
    }

    /// A primary that no longer has its index, or whose index lists only itself, cannot be
    /// rebuilt.
    #[test]
    fn a_primary_without_an_index_for_two_images_is_not_rebuilt() {
        let gain_map = ultra_hdr_gain_map(16, 16);
        let input = ultra_hdr(&gain_map);
        let split = split(&input).unwrap();
        let xmp = common::jpeg_segment(0xE1, &container_xmp(gain_map.len()));
        let primary = jpeg(32, 32, false, &[]);

        let no_index = common::jpeg_with_segments(&primary, std::slice::from_ref(&xmp));
        let index = common::jpeg_segment(0xE2, &common::mpf_index(&[(1, 0)]));
        let one_image = common::jpeg_with_segments(&primary, &[xmp, index]);

        assert!(rebuild(&no_index, &gain_map, &split).is_none());
        assert!(rebuild(&one_image, &gain_map, &split).is_none());
    }

    /// A primary that lost its gain map item is not rebuilt: the output must have an
    /// `Item:Length` when the input had one.
    #[test]
    fn a_primary_without_its_gain_map_item_is_not_rebuilt() {
        let gain_map = ultra_hdr_gain_map(16, 16);
        let input = ultra_hdr(&gain_map);
        let split = split(&input).unwrap();
        let no_item = common::with_mpf(&jpeg(32, 32, false, &[]), &[], &[&gain_map]);
        let base = &no_item[..no_item.len() - gain_map.len()];

        assert!(rebuild(base, &gain_map, &split).is_none());
    }

    /// The rebuilt file must split again into images of the same size and channels.
    #[test]
    fn a_gain_map_of_another_size_or_channel_count_is_not_rebuilt() {
        let input = ultra_hdr(&ultra_hdr_gain_map(16, 16));
        let split = split(&input).unwrap();

        let smaller = ultra_hdr_gain_map(8, 8);
        let color = jpeg(16, 16, false, &[(0xE1, gain_map_hdrgm_xmp())]);

        assert!(rebuild(split.base, &smaller, &split).is_none());
        assert!(rebuild(split.base, &color, &split).is_none());
        assert!(rebuild(split.base, &ultra_hdr_gain_map(16, 16), &split).is_some());
    }

    /// ISO 21496-1: a version-only APP2 segment on the primary, the parameters in the gain
    /// map's. No XMP, so no Item:Length.
    #[test]
    fn an_iso_gain_map_file_splits_and_rebuilds() {
        let parameters = [common::ISO_GAIN_MAP, b"gain map parameters"].concat();
        let gain_map = jpeg(16, 16, false, &[(0xE2, parameters.clone())]);
        let primary = jpeg(32, 32, false, &[]);
        let version = common::jpeg_segment(0xE2, common::ISO_GAIN_MAP);
        let input = common::with_mpf(&primary, &[version], &[&gain_map]);

        let split = split(&input).unwrap();
        let regrown = jpeg(
            16,
            16,
            false,
            &[(0xE2, parameters.clone()), (0xFE, vec![1; 500])],
        );
        let output = rebuild(split.base, &regrown, &split).unwrap();

        assert_eq!(split.variant, Variant::Iso);
        assert_eq!(split.gain_map_markers, vec![(0xE2, parameters)]);
        assert!(
            split
                .base_markers
                .contains(&(0xE2, common::ISO_GAIN_MAP.to_vec()))
        );
        assert!(rebuild(split.base, split.gain_map, &split).unwrap() == input);
        assert_eq!(listed(&output), vec![(split.base.len(), regrown.len())]);
    }

    /// Apple (iOS 14 to 17): the gain map's XMP is in Apple's namespace; the headroom is in
    /// the primary's EXIF maker note, which the primary's markers keep.
    #[test]
    fn an_apple_gain_map_file_splits_with_its_exif() {
        let apple_xmp = br#"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description xmlns:HDRGainMap="http://ns.apple.com/HDRGainMap/1.0/" HDRGainMap:HDRGainMapVersion="65536"/></rdf:RDF></x:xmpmeta>"#;
        let gain_map = jpeg(16, 16, true, &[(0xE1, [XMP_TAG, apple_xmp].concat())]);
        let exif = [b"Exif\0\0".as_slice(), &common::camera_exif(Some(6))].concat();
        let primary = jpeg(32, 32, false, &[]);
        let input = common::with_mpf(&primary, &[common::jpeg_segment(0xE1, &exif)], &[&gain_map]);

        let split = split(&input).unwrap();

        assert_eq!(split.variant, Variant::Apple);
        assert!(split.base_markers.contains(&(0xE1, exif)));
        assert!(rebuild(split.base, split.gain_map, &split).unwrap() == input);
    }

    /// What the metadata policy zeroed whole is not copied into a re-encode: a comment and an
    /// application segment that is not read. EXIF that is not all zeros stays.
    #[test]
    fn segments_zeroed_whole_are_left_out_of_the_markers() {
        let exif = [b"Exif\0\0".as_slice(), &common::camera_exif(Some(6))].concat();
        let segments = [
            common::jpeg_segment(0xFE, &[0; 40]),
            common::jpeg_segment(0xEB, &[0; 40]),
            common::jpeg_segment(0xE1, &[b"Exif\0\0".as_slice(), &[0; 40]].concat()),
            common::jpeg_segment(0xE1, &exif),
        ];
        let gain_map = ultra_hdr_gain_map(16, 16);
        let primary = jpeg(32, 32, false, &[]);
        let xmp = common::jpeg_segment(0xE1, &container_xmp(gain_map.len()));
        let input = common::with_mpf(
            &common::jpeg_with_segments(&primary, &segments),
            &[xmp],
            &[&gain_map],
        );

        let split = split(&input).unwrap();

        let markers: Vec<&[u8]> = split.base_markers.iter().map(|(_, d)| &d[..]).collect();
        assert!(markers.contains(&exif.as_slice()));
        assert_eq!(markers.len(), 3, "the EXIF, the XMP and the index");
    }

    /// The markers to copy into a re-encode leave out JFIF, which the encoder writes; the
    /// index is kept, for the rebuild to rewrite.
    #[test]
    fn the_primary_markers_keep_the_index_and_leave_out_jfif() {
        let input = ultra_hdr(&ultra_hdr_gain_map(16, 16));

        let split = split(&input).unwrap();

        let markers: Vec<u8> = split.base_markers.iter().map(|(m, _)| *m).collect();
        assert_eq!(markers, vec![0xE1, 0xE2]);
        assert!(split.base_markers[1].1.starts_with(b"MPF\0"));
        assert_eq!(split.gain_map_markers, vec![(0xE1, gain_map_hdrgm_xmp())]);
    }
}
