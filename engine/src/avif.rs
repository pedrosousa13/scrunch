//! AVIF with ravif and rav1e (ADR-0001): a lossy quality search for every image (#6). The
//! engine's own output is decoded to score it, with avif-parse for the container and rav1d, a
//! pure-Rust port of dav1d, for the AV1 data.

use std::ops::RangeInclusive;
use std::ptr::NonNull;

use rav1d::include::dav1d::data::Dav1dData;
use rav1d::include::dav1d::dav1d::{Dav1dContext, Dav1dSettings};
use rav1d::include::dav1d::headers::{DAV1D_PIXEL_LAYOUT_I400, DAV1D_PIXEL_LAYOUT_I444};
use rav1d::include::dav1d::picture::Dav1dPicture;
use rav1d::src::lib::{
    dav1d_close, dav1d_data_create, dav1d_data_unref, dav1d_default_settings, dav1d_get_picture,
    dav1d_open, dav1d_picture_unref, dav1d_send_data,
};
use ravif::{BitDepth, Encoder, Img, RGBA8};

/// rav1e speed, 0 (slowest) to 10. See the time budget section of
/// docs/benchmarks/2026-11-29-webp-avif.md: at 10 one trial of a 2880 × 1800 screenshot
/// (encode, decode, score) takes about 0.3 s on an M3 Pro, so the search fits the app's 1 s
/// budget. Speed 8 takes three times as long per encode for files about a quarter smaller.
const SPEED: u8 = 10;

/// The ravif quality settings the lossy search covers. Above 95 the files grow fast for little
/// gain: on the fixtures 100 is three to four times larger for 2 to 5 more SSIMULACRA2 points.
pub(crate) const QUALITIES: RangeInclusive<u8> = 30..=95;
/// The top of ravif's quality range: the search's last resort when nothing up to 95 passes.
pub(crate) const QUALITY_TOP: u8 = 100;

/// Encodes RGBA8 pixels, rows with no padding, at a ravif quality from 1 to 100, with `exif` (a
/// TIFF file) as an Exif item. Opaque images get no alpha channel. Always 10-bit, 4:4:4, BT.601
/// full range.
pub(crate) fn encode(
    rgba: &[u8],
    width: u32,
    height: u32,
    quality: u8,
    exif: Option<&[u8]>,
) -> Option<Vec<u8>> {
    let quality = f32::from(quality.clamp(1, 100));
    let (chunks, []) = rgba.as_chunks::<4>() else {
        return None;
    };
    if chunks.len() != width as usize * height as usize {
        return None;
    }
    const { assert!(size_of::<RGBA8>() == 4 && align_of::<RGBA8>() == 1) };
    // SAFETY: RGBA8 is four u8 fields in r, g, b, a order (repr(C)), with the size and
    // alignment of [u8; 4], so the pixels are viewed in place rather than copied.
    let pixels =
        unsafe { std::slice::from_raw_parts(chunks.as_ptr().cast::<RGBA8>(), chunks.len()) };
    let image = Img::new(pixels, width as usize, height as usize);
    let encoder = match exif {
        Some(exif) => Encoder::new().with_exif(exif),
        None => Encoder::new(),
    };
    encoder
        .with_quality(quality)
        .with_alpha_quality(quality)
        .with_speed(SPEED)
        .with_bit_depth(BitDepth::Ten)
        .encode_rgba(image)
        .ok()
        .map(|encoded| encoded.avif_file)
}

/// Decodes an AVIF the engine wrote, to RGBA8. None when it does not decode, or is not what
/// [`encode`] writes.
pub(crate) fn decode(bytes: &[u8]) -> Option<Vec<u8>> {
    let avif = avif_parse::read_avif(&mut std::io::Cursor::new(bytes)).ok()?;
    let color = decode_av1(&avif.primary_item)?;
    if color.layout != DAV1D_PIXEL_LAYOUT_I444 || color.planes.len() != 3 {
        return None;
    }
    let alpha = match &avif.alpha_item {
        Some(item) => {
            let alpha = decode_av1(item)?;
            let fits = alpha.layout == DAV1D_PIXEL_LAYOUT_I400
                && (alpha.width, alpha.height) == (color.width, color.height);
            fits.then_some(alpha)?.planes.into_iter().next()
        }
        None => None,
    };
    let [y, cb, cr] = &color.planes[..] else {
        return None;
    };
    let mut rgba = Vec::with_capacity(y.len() * 4);
    for i in 0..y.len() {
        let [r, g, b] = ycbcr_to_rgb(y[i], cb[i], cr[i]);
        let a = alpha
            .as_ref()
            .map_or(255, |a| ten_to_eight(f32::from(a[i])));
        rgba.extend_from_slice(&[r, g, b, a]);
    }
    Some(rgba)
}

/// BT.601 luma weights, as ravif uses them.
const KR: f32 = 0.299;
const KB: f32 = 0.114;

/// Full-range 10-bit BT.601 YCbCr to 8-bit RGB, the inverse of ravif's conversion.
fn ycbcr_to_rgb(y: u16, cb: u16, cr: u16) -> [u8; 3] {
    let (y, cb, cr) = (f32::from(y), f32::from(cb) - 512.0, f32::from(cr) - 512.0);
    let r = y + 2.0 * (1.0 - KR) * cr;
    let b = y + 2.0 * (1.0 - KB) * cb;
    let g = (y - KR * r - KB * b) / (1.0 - KR - KB);
    [r, g, b].map(ten_to_eight)
}

fn ten_to_eight(v: f32) -> u8 {
    (v * 255.0 / 1023.0).round().clamp(0.0, 255.0) as u8
}

/// One decoded AV1 frame: its planes, 16 bits per sample, rows with no padding.
struct Frame {
    width: usize,
    height: usize,
    layout: u32,
    planes: Vec<Vec<u16>>,
}

/// Decodes the one frame of an AV1 still image with rav1d, on all cores. Only 10-bit
/// frames are accepted: the only kind [`encode`] writes, and the only kind this build of rav1d
/// decodes.
fn decode_av1(obus: &[u8]) -> Option<Frame> {
    // SAFETY: rav1d's C API, used as dav1d documents it. Every out-pointer is a live local.
    // The context, data and picture are released on every path below, once each.
    unsafe {
        let mut settings = std::mem::MaybeUninit::<Dav1dSettings>::uninit();
        dav1d_default_settings(NonNull::new(settings.as_mut_ptr())?);
        let mut settings = settings.assume_init();
        // 0: one thread per core. ravif writes many tiles, which decode in parallel.
        settings.n_threads = 0;
        settings.max_frame_delay = 1;
        let mut context: Option<Dav1dContext> = None;
        if dav1d_open(NonNull::new(&mut context), NonNull::new(&mut settings)).0 != 0 {
            return None;
        }
        let mut data = Dav1dData::default();
        let buffer = dav1d_data_create(NonNull::new(&mut data), obus.len());
        let mut picture = Dav1dPicture::default();
        let decoded = !buffer.is_null() && {
            std::ptr::copy_nonoverlapping(obus.as_ptr(), buffer, obus.len());
            dav1d_send_data(context, NonNull::new(&mut data)).0 == 0
                && dav1d_get_picture(context, NonNull::new(&mut picture)).0 == 0
        };
        let frame = decoded.then(|| read_planes(&picture)).flatten();
        dav1d_picture_unref(NonNull::new(&mut picture));
        dav1d_data_unref(NonNull::new(&mut data));
        dav1d_close(NonNull::new(&mut context));
        frame
    }
}

/// Copies a decoded picture's planes out.
///
/// # Safety
///
/// `picture` must be a picture rav1d returned, not yet released.
unsafe fn read_planes(picture: &Dav1dPicture) -> Option<Frame> {
    let (width, height) = (
        usize::try_from(picture.p.w).ok()?,
        usize::try_from(picture.p.h).ok()?,
    );
    if picture.p.bpc != 10 {
        return None;
    }
    let layout = picture.p.layout;
    let count = if layout == DAV1D_PIXEL_LAYOUT_I400 {
        1
    } else if layout == DAV1D_PIXEL_LAYOUT_I444 {
        3
    } else {
        return None;
    };
    let mut planes = Vec::with_capacity(count);
    for (i, data) in picture.data.iter().take(count).enumerate() {
        let data = data.as_ref()?.as_ptr().cast::<u16>();
        // Strides are in bytes: index 0 for luma, 1 for both chroma planes.
        let stride = usize::try_from(picture.stride[usize::from(i > 0)]).ok()? / 2;
        if stride < width {
            return None;
        }
        let mut plane = Vec::with_capacity(width * height);
        for row in 0..height {
            // SAFETY: rav1d allocates `height` rows of `stride` bytes for each plane.
            let row = unsafe { std::slice::from_raw_parts(data.add(row * stride), width) };
            plane.extend_from_slice(row);
        }
        planes.push(plane);
    }
    Some(Frame {
        width,
        height,
        layout,
        planes,
    })
}

/// Adds an ICC profile to an AVIF that ravif wrote, so the colors show as in the input: a `colr`
/// box of type `prof` among the item properties, associated with the primary (color) item. The
/// `nclx` box ravif writes stays: with both, the profile gives the colors and `nclx` the matrix.
///
/// Handles exactly the layout avif-serialize writes: `ftyp`, `meta`, then `mdat`; in `meta`,
/// `pitm` and `iloc` version 0 with 4-byte offsets and no base offset, then `iprp` last, with
/// `ipco` and `ipma` version 0. The new box makes `meta` longer, so every `iloc` offset into
/// `mdat` moves by as much. None when the file has another layout.
pub(crate) fn with_icc(avif: &[u8], icc: &[u8]) -> Option<Vec<u8>> {
    let layout = Layout::of(avif)?;
    let (meta_at, meta_end) = (layout.meta_at, layout.meta_end);
    let children = &layout.children;
    let (pitm_at, _) = find(children, b"pitm")?;
    let (iloc_at, iloc_end) = find(children, b"iloc")?;
    let (iprp_at, iprp_end) = find(children, b"iprp")?;
    if iprp_end != meta_end {
        return None;
    }
    let props = boxes(avif, iprp_at + 8, iprp_end)?;
    let (ipco_at, ipco_end) = find(&props, b"ipco")?;
    let (ipma_at, ipma_end) = find(&props, b"ipma")?;
    if u32_at(avif, pitm_at + 8)? != 0
        || u32_at(avif, iloc_at + 8)? != 0
        || u32_at(avif, ipma_at + 8)? != 0
    {
        return None;
    }
    let primary = u16_at(avif, pitm_at + 12)?;
    // The new property's index, counted from 1, must fit in ipma's 7 bits.
    let index = u8::try_from(boxes(avif, ipco_at + 8, ipco_end)?.len() + 1)
        .ok()
        .filter(|&i| i < 0x80)?;

    // The primary item's association list in ipma: item ID, count, one byte per property.
    let mut at = ipma_at + 16;
    let mut count_at = None;
    for _ in 0..u32_at(avif, ipma_at + 12)? {
        let count = usize::from(*avif.get(at + 2)?);
        if u16_at(avif, at)? == primary {
            count_at = Some(at + 2);
        }
        at += 3 + count;
    }
    if at != ipma_end {
        return None;
    }
    let count_at = count_at?;
    let insert_at = count_at + 1 + usize::from(avif[count_at]);

    let colr = new_box(b"colr", &[b"prof", icc])?;
    let grow = colr.len() + 1;
    let mut out = avif.to_vec();
    out[count_at] = out[count_at].checked_add(1)?;
    grow_box(&mut out, meta_at, grow)?;
    grow_box(&mut out, iprp_at, grow)?;
    grow_box(&mut out, ipco_at, colr.len())?;
    grow_box(&mut out, ipma_at, 1)?;
    shift_iloc(avif, &mut out, iloc_at, iloc_end, grow)?;
    // Insert the later position first, so the earlier one stays where it is.
    out.insert(insert_at, index);
    out.splice(ipco_end..ipco_end, colr);
    Some(out)
}

/// Adds an XMP packet to an AVIF that ravif wrote (and [`with_icc`] may have changed), so the
/// metadata the policy keeps stays, as the HEIF specification (ISO/IEC 23008-12) stores XMP: an
/// item of type `mime` with the content type `application/rdf+xml`, an `infe` entry in `iinf`, a
/// `cdsc` reference in `iref` from it to the primary item, which it describes (an `iref` box is
/// made when ravif wrote none), and its bytes at the end of `mdat`, where an `iloc` entry points.
///
/// Handles exactly the layout avif-serialize writes, as [`with_icc`] does: `ftyp`, `meta`, then
/// `mdat`; in `meta`, `pitm`, `iloc` version 0 with 4-byte offsets and no base offset, `iinf`
/// version 0 with `infe` version 2 entries, an optional `iref` version 0, and `iprp` last. The
/// new entries make `meta` longer, so every `iloc` offset into `mdat` moves by as much. None
/// when the file has another layout.
pub(crate) fn with_xmp(avif: &[u8], xmp: &[u8]) -> Option<Vec<u8>> {
    let layout = Layout::of(avif)?;
    if layout.mdat_end != avif.len() {
        return None;
    }
    let (meta_at, mdat_at) = (layout.meta_at, layout.mdat_at);
    let children = &layout.children;
    let (pitm_at, _) = find(children, b"pitm")?;
    let (iloc_at, iloc_end) = find(children, b"iloc")?;
    let (iinf_at, iinf_end) = find(children, b"iinf")?;
    let iref = find(children, b"iref");
    let (iprp_at, _) = find(children, b"iprp")?;
    let in_order =
        iloc_end <= iinf_at && iref.is_none_or(|(at, end)| iinf_end <= at && end <= iprp_at);
    if !in_order || iinf_end > iprp_at {
        return None;
    }
    if u32_at(avif, pitm_at + 8)? != 0
        || u32_at(avif, iloc_at + 8)? != 0
        || u32_at(avif, iinf_at + 8)? != 0
    {
        return None;
    }
    if iref.is_some_and(|(at, _)| u32_at(avif, at + 8) != Some(0)) {
        return None;
    }
    let primary = u16_at(avif, pitm_at + 12)?;
    // The new item's ID: one past the highest in `iinf`, whose entries are `infe` version 2.
    let entries = boxes(avif, iinf_at + 14, iinf_end)?;
    if entries.len() != usize::from(u16_at(avif, iinf_at + 12)?) {
        return None;
    }
    let mut highest = 0;
    for &(name, at, _) in &entries {
        if &name != b"infe" || *avif.get(at + 8)? != 2 {
            return None;
        }
        highest = highest.max(u16_at(avif, at + 12)?);
    }
    let id = highest.checked_add(1)?;

    let infe = new_box(
        b"infe",
        &[
            b"\x02\0\0\0",
            &id.to_be_bytes(),
            &[0, 0],
            b"mime\0application/rdf+xml\0",
        ],
    )?;
    let cdsc = new_box(
        b"cdsc",
        &[
            &id.to_be_bytes(),
            &1u16.to_be_bytes(),
            &primary.to_be_bytes(),
        ],
    )?;
    let iref_box = match iref {
        Some(_) => cdsc.clone(),
        None => new_box(b"iref", &[b"\0\0\0\0", &cdsc])?,
    };
    // The offset is written once `grow` is known; it takes 4 bytes either way.
    let length = u32::try_from(xmp.len()).ok()?;
    let mut iloc_entry = [
        &id.to_be_bytes()[..],
        &[0, 0, 0, 1],
        &0u32.to_be_bytes(),
        &length.to_be_bytes(),
    ]
    .concat();
    let grow = iloc_entry.len() + infe.len() + iref_box.len();
    // The XMP goes at the end of `mdat`, the end of the file, which moves by `grow`.
    let offset = u32::try_from(avif.len() + grow).ok()?;
    iloc_entry[6..10].copy_from_slice(&offset.to_be_bytes());

    let mut out = avif.to_vec();
    grow_box(&mut out, meta_at, grow)?;
    grow_box(&mut out, iloc_at, iloc_entry.len())?;
    grow_box(&mut out, iinf_at, infe.len())?;
    if let Some((iref_at, _)) = iref {
        grow_box(&mut out, iref_at, cdsc.len())?;
    }
    grow_box(&mut out, mdat_at, xmp.len())?;
    out[iinf_at + 12..iinf_at + 14]
        .copy_from_slice(&u16::try_from(entries.len() + 1).ok()?.to_be_bytes());
    shift_iloc(avif, &mut out, iloc_at, iloc_end, grow)?;
    let items = u16_at(avif, iloc_at + 14)?;
    out[iloc_at + 14..iloc_at + 16].copy_from_slice(&items.checked_add(1)?.to_be_bytes());
    // Insert the later positions first, so the earlier ones stay where they are.
    out.extend_from_slice(xmp);
    let iref_end = iref.map_or(iinf_end, |(_, end)| end);
    out.splice(iref_end..iref_end, iref_box);
    out.splice(iinf_end..iinf_end, infe);
    out.splice(iloc_end..iloc_end, iloc_entry);
    Some(out)
}

/// The top level of an AVIF that ravif wrote: `ftyp`, `meta`, then `mdat`, and the boxes in
/// `meta`.
struct Layout {
    meta_at: usize,
    meta_end: usize,
    mdat_at: usize,
    mdat_end: usize,
    children: Vec<([u8; 4], usize, usize)>,
}

impl Layout {
    /// None when the file has another top level.
    fn of(avif: &[u8]) -> Option<Self> {
        let top = boxes(avif, 0, avif.len())?;
        let [
            (ftyp, ..),
            (meta, meta_at, meta_end),
            (mdat, mdat_at, mdat_end),
        ] = top[..]
        else {
            return None;
        };
        if (&ftyp, &meta, &mdat) != (b"ftyp", b"meta", b"mdat") {
            return None;
        }
        // `meta` is a full box: 4 bytes of version and flags before its children.
        let children = boxes(avif, meta_at + 12, meta_end)?;
        Some(Self {
            meta_at,
            meta_end,
            mdat_at,
            mdat_end,
            children,
        })
    }
}

/// The start and end of the first box named `name` in `list`.
fn find(list: &[([u8; 4], usize, usize)], name: &[u8; 4]) -> Option<(usize, usize)> {
    list.iter()
        .find(|(n, ..)| n == name)
        .map(|&(_, at, end)| (at, end))
}

fn u16_at(data: &[u8], at: usize) -> Option<u16> {
    Some(u16::from_be_bytes(*data.get(at..)?.first_chunk()?))
}

fn u32_at(data: &[u8], at: usize) -> Option<u32> {
    Some(u32::from_be_bytes(*data.get(at..)?.first_chunk()?))
}

/// A box named `name` with `parts` as its contents, its size counted from them.
fn new_box(name: &[u8; 4], parts: &[&[u8]]) -> Option<Vec<u8>> {
    let size = 8 + parts.iter().map(|part| part.len()).sum::<usize>();
    Some(
        [
            &u32::try_from(size).ok()?.to_be_bytes()[..],
            name,
            &parts.concat(),
        ]
        .concat(),
    )
}

/// Makes the box at `box_at` in `out` `by` bytes longer.
fn grow_box(out: &mut [u8], box_at: usize, by: usize) -> Option<()> {
    let size = usize::try_from(u32_at(out, box_at)?).ok()? + by;
    out[box_at..box_at + 4].copy_from_slice(&u32::try_from(size).ok()?.to_be_bytes());
    Some(())
}

/// Moves every offset of the `iloc` box at `iloc_at` to `iloc_end` in `avif` by `by` bytes,
/// written in `out`. None unless the box has 4-byte offsets and lengths and no base offset.
fn shift_iloc(
    avif: &[u8],
    out: &mut [u8],
    iloc_at: usize,
    iloc_end: usize,
    by: usize,
) -> Option<()> {
    // iloc: sizes byte 0x44 (4-byte offsets and lengths), no base offset, then the items.
    if avif.get(iloc_at + 12..iloc_at + 14)? != [0x44, 0x00] {
        return None;
    }
    let mut at = iloc_at + 16;
    for _ in 0..u16_at(avif, iloc_at + 14)? {
        let extents = u16_at(avif, at + 4)?;
        at += 6;
        for _ in 0..extents {
            let offset = usize::try_from(u32_at(avif, at)?).ok()? + by;
            out[at..at + 4].copy_from_slice(&u32::try_from(offset).ok()?.to_be_bytes());
            at += 8;
        }
    }
    (at == iloc_end).then_some(())
}

/// The boxes from `at` to `end`: name, start and end of each. None when one runs past `end`, or
/// uses a 64-bit or open-ended size, which ravif never writes.
fn boxes(data: &[u8], mut at: usize, end: usize) -> Option<Vec<([u8; 4], usize, usize)>> {
    let mut list = Vec::new();
    while at < end {
        let size = usize::try_from(u32::from_be_bytes(*data.get(at..)?.first_chunk()?)).ok()?;
        let name = *data.get(at + 4..)?.first_chunk::<4>()?;
        if size < 8 || at + size > end {
            return None;
        }
        list.push((name, at, at + size));
        at += size;
    }
    Some(list)
}
