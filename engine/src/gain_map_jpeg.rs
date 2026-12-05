//! The container of a gain map JPEG (#171): the primary (SDR base) image, then the gain map
//! image, which the primary's Multi-Picture Format index lists. Split into its two images, each
//! can be re-encoded on its own; rebuilt, the index gets the new sizes and offsets, and the
//! primary's XMP `Item:Length` (Ultra HDR's container directory) the gain map's new length.
//!
//! No encoder here: this module only reads and writes the container. A child of
//! [`crate::metadata`], so it reads JPEG structure the one way the rest of the engine does.

use super::{
    APPLE_GAIN_MAP_NAMESPACE, EXIF_TAG, HDRGM_NAMESPACE, Jpeg, MPF_TAG, MpfEntry, PHOTOSHOP_TAG,
    Piece, Segment, Tiff, contains, mpf_entries, walk_jpeg,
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
}

/// An image's width, height and number of channels, from its frame header.
type Frame = (u16, u16, u8);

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
    match gain_map_item(&primary)? {
        Some((_, length)) if length != gain_map.len() => return None,
        _ => {}
    }
    Some(GainMapJpeg {
        base,
        gain_map,
        variant,
        base_markers: markers(&primary),
        gain_map_markers: markers(&image),
        frames: [frame(&primary)?, frame(&image)?],
    })
}

/// Puts `base` and `gain_map`, each a whole JPEG with the markers of `original`'s images, back
/// together: the primary's index gets the new sizes and offsets, and its `Item:Length` the
/// gain map's new length. None when the parts cannot be read, the index cannot be rewritten, or
/// the output does not split again into the same variant, with images of the same size and
/// number of channels as `original`'s.
pub(crate) fn rebuild(base: &[u8], gain_map: &[u8], original: &GainMapJpeg<'_>) -> Option<Vec<u8>> {
    let mut output = with_item_length(base, gain_map.len())?;
    set_index(&mut output, gain_map.len())?;
    output.extend_from_slice(gain_map);
    let again = split(&output)?;
    let same = again.variant == original.variant && again.frames == original.frames;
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

/// The container directory's gain map item in an XMP packet: where its `Item:Length` value is
/// in the packet, and the value. The item is the element with `Item:Semantic="GainMap"`.
/// Some(None) when there is no such item; None when it has no `Item:Length` attribute that
/// can be read.
fn item_length(xmp: &[u8]) -> Option<Option<(std::ops::Range<usize>, usize)>> {
    const SEMANTIC: &[u8] = b"Item:Semantic=\"GainMap\"";
    const LENGTH: &[u8] = b"Item:Length=\"";
    let Some(at) = super::find(xmp, SEMANTIC) else {
        return Some(None);
    };
    let start = xmp[..at].iter().rposition(|&b| b == b'<')?;
    let end = at + xmp[at..].iter().position(|&b| b == b'>')?;
    let element = &xmp[start..end];
    let value_at = start + super::find(element, LENGTH)? + LENGTH.len();
    let digits = xmp[value_at..end]
        .iter()
        .take_while(|b| b.is_ascii_digit())
        .count();
    if digits == 0 || xmp.get(value_at + digits) != Some(&b'"') {
        return None;
    }
    let value = std::str::from_utf8(&xmp[value_at..value_at + digits])
        .ok()?
        .parse()
        .ok()?;
    Some(Some((value_at..value_at + digits, value)))
}

/// The gain map item of the primary's XMP packet ([`item_length`]): the segment's data, the
/// range of the value in it, and the value. Some(None) when no packet has one; None when one
/// cannot be read or more than one has one.
#[allow(clippy::type_complexity)]
fn gain_map_item<'a>(
    primary: &Jpeg<'a>,
) -> Option<Option<((&'a [u8], std::ops::Range<usize>), usize)>> {
    let mut found = None;
    for (marker, data) in primary.segments() {
        if !matches!(Segment::of(marker, data), Segment::Xmp) {
            continue;
        }
        if let Some((range, value)) = item_length(data)? {
            if found.is_some() {
                return None;
            }
            found = Some(((data, range), value));
        }
    }
    Some(found)
}

/// `base` with its gain map item's `Item:Length` set to `length`, when it has one.
fn with_item_length(base: &[u8], length: usize) -> Option<Vec<u8>> {
    let jpeg = walk_jpeg(base).filter(|jpeg| jpeg.trailer.is_empty())?;
    let Some(((item, range), _)) = gain_map_item(&jpeg)? else {
        return Some(base.to_vec());
    };
    let mut output = Vec::with_capacity(base.len() + 8);
    for piece in &jpeg.pieces {
        match *piece {
            Piece::Raw(raw) => output.extend_from_slice(raw),
            Piece::Segment { marker, data } => {
                let patched;
                let data = if std::ptr::eq(data, item) {
                    let digits = length.to_string();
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
    /// The MP Entry tag: 16 bytes per image, its size at 4 and its offset at 8.
    const MP_ENTRY: u16 = 0xB002;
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
    if entry.size != 32 {
        return None;
    }
    let fields = [
        (entry.value_at + 4, base.len()),
        (entry.value_at + 16 + 4, gain_map_length),
        (entry.value_at + 16 + 8, base.len().checked_sub(header_at)?),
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

/// An image's size and number of channels, from its frame header.
fn frame(jpeg: &Jpeg<'_>) -> Option<Frame> {
    let (_, header) = jpeg.segments().find(|&(marker, _)| {
        matches!(marker, 0xC0..=0xCF) && !matches!(marker, 0xC4 | 0xC8 | 0xCC)
    })?;
    let [_, h0, h1, w0, w1, channels, ..] = *header else {
        return None;
    };
    Some((
        u16::from_be_bytes([w0, w1]),
        u16::from_be_bytes([h0, h1]),
        channels,
    ))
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
        crate::jpeg_encode::encode(&image, 90, markers).unwrap()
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
