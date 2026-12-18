//! GIF (#131): shrinks a GIF, animated or not, into a GIF with every frame, its delay, the loop
//! count and transparency kept. Never flattens the animation.
//!
//! Lossless candidates keep every pixel of every frame as it shows:
//! - the same frames, each with only the palette entries it uses, LZW-compressed again;
//! - the frames rebuilt from how each one shows on the canvas: each covers only the area that
//!   changed since the last, with the pixels that did not change transparent, and one global
//!   palette when every frame's colors fit in it.
//!
//! The lossy candidates (Balanced, Smallest) are the rebuilt frames in one palette that
//! libimagequant makes from the frames, of fewer and fewer colors, while sampled frames meet the
//! preset's SSIMULACRA2 target: each pixel the nearest color, and the frames dithered by
//! libimagequant (#252), which an already dithered GIF needs to meet the target.
//!
//! The pixels are decoded by the pure-Rust gif crate (ADR-0001). The metadata policy applies to
//! comment and application extensions; the loop count (NETSCAPE2.0, ANIMEXTS1.0) and an ICC
//! profile (ICCRGBG1) always stay. Plain text extensions, which no browser draws, are dropped.

use std::borrow::Cow;
use std::collections::HashMap;

use imagequant::RGBA;

use crate::budget::Deadline;
use crate::score::Scorer;
use crate::{Candidate, EngineError, MAX_PIXELS, MetadataPolicy, Search, check_size};

/// "GIF87a" and "GIF89a": a GIF's first 6 bytes.
pub(crate) fn is_gif(input: &[u8]) -> bool {
    input.starts_with(b"GIF87a") || input.starts_with(b"GIF89a")
}

/// The most frame pixels a GIF may have in all, each one byte (a palette index) as decoded.
const MAX_FRAME_PIXELS: u64 = 2 * MAX_PIXELS;

/// The most frames a GIF may have (#311), past any real animation: 16 minutes at 10 ms a frame.
/// A frame of 1 pixel costs about 15 bytes of file, but decoded it takes about 80 bytes (the
/// frame and the allocation for its pixels) plus a copy of its local palette, up to 768 bytes,
/// and as much again in each candidate that holds one canvas per frame: without the limit,
/// memory grew about 34 times faster than the file. With it, the decoded frames take at most
/// about 85 MB beside their pixels, which the limits above bound: about 8 MB, and up to 77 MB
/// more only for a file of at least 78 MB, as each local palette is in the file too. The decode
/// stops at the frame past the limit, so the candidates never hold more frames.
pub const MAX_FRAMES: usize = 100_000;

/// The most canvas pixels the frames as they show may have, the canvas times the frame count,
/// each RGBA: 400 MB, as one image at [`MAX_PIXELS`]. The rebuilt and lossy candidates hold
/// them, and besides them only a few canvases at a time: the lossy search remaps one frame at a
/// time, to score it or to rebuild it. A longer animation gets only the lossless candidate that
/// keeps its frames.
const MAX_CANVAS_PIXELS: u64 = MAX_PIXELS;

/// The palette sizes the lossy search tries, largest first. One entry of 256 stays free for the
/// transparent index.
const LOSSY_COLORS: [u32; 8] = [255, 128, 64, 32, 16, 8, 4, 2];

/// How strongly the dithered lossy candidates dither (#252), from 0 to 1. Half of libimagequant's
/// full error diffusion met the Balanced target where full diffusion missed it, on the app tests'
/// animated.gif (ImageIO-dithered), and did as well on the other benchmark GIFs.
const DITHERING_LEVEL: f32 = 0.5;

/// How many frames, spread over the animation, are scored; the palette is made from 4 times as
/// many.
const SAMPLED_FRAMES: usize = 8;

fn invalid(reason: impl std::fmt::Display) -> EngineError {
    EngineError::InvalidGif {
        reason: reason.to_string(),
    }
}

/// An extension block of the input that the output keeps: its label and the data of its
/// sub-blocks.
struct Extension {
    label: u8,
    blocks: Vec<Vec<u8>>,
}

/// The extensions the output keeps under `policy`, in their order in the input. Reads the
/// block structure of the whole file through the trailer, so a block cut short is an error. A
/// file that ends after a frame without the trailer ends there, as the gif crate reads it.
fn kept_extensions(input: &[u8], policy: MetadataPolicy) -> Result<Vec<Extension>, EngineError> {
    let cut = || invalid("the file is cut short");
    let byte = |at: usize| input.get(at).copied().ok_or_else(cut);
    // Sub-blocks from `at`, through the empty one that ends them; returns their data and the
    // offset after them.
    let sub_blocks = |mut at: usize| -> Result<(Vec<Vec<u8>>, usize), EngineError> {
        let mut blocks = Vec::new();
        loop {
            let len = byte(at)? as usize;
            at += 1;
            if len == 0 {
                return Ok((blocks, at));
            }
            blocks.push(input.get(at..at + len).ok_or_else(cut)?.to_vec());
            at += len;
        }
    };
    let table = |flags: u8| {
        if flags & 0x80 != 0 {
            3 << ((flags & 7) + 1)
        } else {
            0
        }
    };
    let mut at = 13 + table(byte(10)?);
    let mut kept = Vec::new();
    let mut framed = false;
    loop {
        if framed && at == input.len() {
            return Ok(kept);
        }
        match byte(at)? {
            0x21 => {
                let label = byte(at + 1)?;
                let (blocks, next) = sub_blocks(at + 2)?;
                if keeps(label, &blocks, policy) {
                    kept.push(Extension { label, blocks });
                }
                at = next;
            }
            0x2C => {
                let flags = byte(at + 9)?;
                // The descriptor, the local color table, then the LZW minimum code size.
                let data = at + 10 + table(flags) + 1;
                at = sub_blocks(data)?.1;
                framed = true;
            }
            0x3B => return Ok(kept),
            other => return Err(invalid(format!("unknown block 0x{other:02X}"))),
        }
    }
}

/// Whether an extension stays under `policy`. Graphic control extensions are written again
/// with each frame, and plain text ones are dropped. The loop count and the ICC profile always
/// stay; comments and other application data are other metadata: an XMP packet or a comment
/// that mentions GPS may hold a location, and so may application data that is not read. The
/// sub-blocks are searched joined, so a GPS split over two is seen.
fn keeps(label: u8, blocks: &[Vec<u8>], policy: MetadataPolicy) -> bool {
    let gps = |bytes: &[u8]| crate::metadata::contains(bytes, b"GPS");
    match label {
        0xFE => policy.keeps_other(gps(&blocks.concat())),
        0xFF => {
            let id = blocks.first().map(Vec::as_slice).unwrap_or_default();
            match id {
                b"NETSCAPE2.0" | b"ANIMEXTS1.0" | b"ICCRGBG1012" => true,
                b"XMP DataXMP" => {
                    // XMP's text has the length bytes of its sub-blocks in it; a writer that
                    // splits it as plain data does not.
                    let text: Vec<u8> = blocks[1..]
                        .iter()
                        .flat_map(|b| [&[b.len() as u8][..], b].concat())
                        .collect();
                    policy.keeps_other(gps(&text) || gps(&blocks[1..].concat()))
                }
                _ => policy.keeps_other(true),
            }
        }
        _ => false,
    }
}

/// The input's frames as decoded: palette indices, deinterlaced, with the global palette.
struct Decoded {
    width: u16,
    height: u16,
    global: Option<Vec<u8>>,
    frames: Vec<::gif::Frame<'static>>,
}

fn decode(input: &[u8]) -> Result<Decoded, EngineError> {
    let mut options = ::gif::DecodeOptions::new();
    options.set_color_output(::gif::ColorOutput::Indexed);
    // One frame's indices may take at most the largest image the engine accepts.
    options.set_memory_limit(::gif::MemoryLimit::Bytes(
        std::num::NonZeroU64::new(MAX_PIXELS).expect("not zero"),
    ));
    let mut decoder = options.read_info(input).map_err(invalid)?;
    let (width, height) = (decoder.width(), decoder.height());
    check_size(u32::from(width), u32::from(height))?;
    let global = decoder.global_palette().map(<[u8]>::to_vec);
    let mut frames = Vec::new();
    let mut pixels: u64 = 0;
    loop {
        let frame = match decoder.read_next_frame() {
            Ok(Some(frame)) => frame,
            Ok(None) => break,
            // The file ends after a frame without the trailer: [`kept_extensions`] has read
            // every block whole.
            Err(::gif::DecodingError::UnexpectedEof) if !frames.is_empty() => break,
            Err(error) => return Err(invalid(error)),
        };
        pixels += u64::from(frame.width) * u64::from(frame.height);
        if pixels > MAX_FRAME_PIXELS || frames.len() == MAX_FRAMES {
            return Err(EngineError::ImageTooLarge {
                width: u32::from(width),
                height: u32::from(height),
            });
        }
        let palette = frame.palette.as_deref().or(global.as_deref());
        let colors = palette.map_or(0, |p| p.len() / 3);
        // Viewers differ on such a pixel, so no output could show it as the input does.
        if frame
            .buffer
            .iter()
            .any(|&i| Some(i) != frame.transparent && usize::from(i) >= colors)
        {
            return Err(invalid("a pixel's index is outside the palette"));
        }
        frames.push(frame.clone());
    }
    if frames.is_empty() {
        return Err(invalid("the file has no frame"));
    }
    Ok(Decoded {
        width,
        height,
        global,
        frames,
    })
}

/// Finds the smallest GIF that meets `target` (None: lossless only), with the extensions the
/// metadata policy keeps. The input's bytes are never a candidate; the caller keeps the input
/// when nothing is smaller.
pub(crate) fn optimize(
    input: &[u8],
    target: Option<f64>,
    policy: MetadataPolicy,
    deadline: &Deadline,
) -> Result<Search, EngineError> {
    let extensions = kept_extensions(input, policy)?;
    let decoded = decode(input)?;
    let mut search = Search::default();
    let lossless = |bytes: Option<Vec<u8>>| {
        bytes.map(|bytes| Candidate {
            bytes,
            score: 100.0,
        })
    };
    search
        .candidates
        .extend(lossless(same_frames(&decoded, &extensions)));
    let canvas = u64::from(decoded.width) * u64::from(decoded.height);
    // An empty canvas shows nothing to rebuild the frames from.
    if canvas == 0 || canvas * decoded.frames.len() as u64 > MAX_CANVAS_PIXELS {
        search.transparent = decoded.frames.iter().any(|f| f.transparent.is_some());
        return Ok(search);
    }
    let shown = play(&decoded);
    search.transparent = shown.iter().any(|f| crate::has_transparency(f));
    let delays: Vec<u16> = decoded.frames.iter().map(|f| f.delay).collect();
    let (width, height) = (decoded.width, decoded.height);
    search.candidates.extend(lossless(rebuilt(
        width,
        height,
        &delays,
        |n| Cow::Borrowed(&shown[n]),
        &extensions,
    )));
    if let Some(target) = target {
        lossy(
            width,
            height,
            &shown,
            &delays,
            &extensions,
            target,
            deadline,
            &mut search,
        );
    }
    Ok(search)
}

/// Writes a GIF: the logical screen, the extensions, then the frames.
fn write(
    width: u16,
    height: u16,
    global: &[u8],
    extensions: &[Extension],
    frames: &[::gif::Frame<'_>],
) -> Option<Vec<u8>> {
    let mut out = Vec::new();
    {
        let mut encoder = ::gif::Encoder::new(&mut out, width, height, global).ok()?;
        for extension in extensions {
            let blocks: Vec<&[u8]> = extension.blocks.iter().map(Vec::as_slice).collect();
            encoder
                .write_raw_extension(::gif::AnyExtension(extension.label), &blocks)
                .ok()?;
        }
        for frame in frames {
            encoder.write_frame(frame).ok()?;
        }
        // Writes the trailer.
        encoder.into_inner().ok()?;
    }
    Some(out)
}

/// A palette of the colors `used` marks in `palette`, without duplicates, and a transparent
/// entry after them when `transparent` is set and there is room. Returns the new palette, the
/// new index of each old one, and the new transparent index.
fn trimmed(
    palette: &[u8],
    used: &[bool; 256],
    transparent: bool,
) -> (Vec<u8>, [u8; 256], Option<u8>) {
    let mut map = [0u8; 256];
    let mut colors: Vec<[u8; 3]> = Vec::new();
    for (index, color) in palette.as_chunks::<3>().0.iter().enumerate().take(256) {
        if !used[index] {
            continue;
        }
        let at = colors.iter().position(|c| c == color).unwrap_or_else(|| {
            colors.push(*color);
            colors.len() - 1
        });
        map[index] = at as u8;
    }
    let clear = (transparent && colors.len() < 256).then(|| {
        colors.push([0, 0, 0]);
        (colors.len() - 1) as u8
    });
    // A palette of 0 colors is not valid: keep one.
    if colors.is_empty() {
        colors.push([0, 0, 0]);
    }
    (colors.concat(), map, clear)
}

/// The lossless candidate that keeps the input's frames as they are, each with only the palette
/// entries it uses (the global palette with those any frame that has none uses), LZW-compressed
/// again. None when a palette is full and a transparent index has no entry to go to.
fn same_frames(decoded: &Decoded, extensions: &[Extension]) -> Option<Vec<u8>> {
    let uses = |frame: &::gif::Frame<'_>, used: &mut [bool; 256]| {
        for &i in frame.buffer.iter() {
            if Some(i) != frame.transparent {
                used[usize::from(i)] = true;
            }
        }
    };
    let mut global_used = [false; 256];
    let mut global_clear = false;
    for frame in decoded.frames.iter().filter(|f| f.palette.is_none()) {
        uses(frame, &mut global_used);
        global_clear |= frame.transparent.is_some();
    }
    let (global, global_map, global_clear) = match &decoded.global {
        Some(palette) => trimmed(palette, &global_used, global_clear),
        None => (Vec::new(), [0; 256], None),
    };
    let mut frames = Vec::with_capacity(decoded.frames.len());
    for frame in &decoded.frames {
        let (palette, map, clear) = match &frame.palette {
            Some(palette) => {
                let mut used = [false; 256];
                uses(frame, &mut used);
                let (palette, map, clear) = trimmed(palette, &used, frame.transparent.is_some());
                (Some(palette), map, clear)
            }
            None => (None, global_map, global_clear),
        };
        if frame.transparent.is_some() && clear.is_none() {
            return None;
        }
        let buffer: Vec<u8> = frame
            .buffer
            .iter()
            .map(|&i| {
                if Some(i) == frame.transparent {
                    clear.unwrap_or_default()
                } else {
                    map[usize::from(i)]
                }
            })
            .collect();
        frames.push(::gif::Frame {
            delay: frame.delay,
            dispose: frame.dispose,
            transparent: clear.filter(|_| frame.transparent.is_some()),
            needs_user_input: frame.needs_user_input,
            top: frame.top,
            left: frame.left,
            width: frame.width,
            height: frame.height,
            interlaced: false,
            palette,
            buffer: buffer.into(),
        });
    }
    write(decoded.width, decoded.height, &global, extensions, &frames)
}

/// Each frame as it shows: RGBA, each pixel opaque or clear (0, 0, 0, 0). The canvas starts
/// clear; a frame is drawn over it, then disposed of as it says: its area cleared (as browsers
/// show the background), or the canvas put back as it was before the frame.
fn play(decoded: &Decoded) -> Vec<Vec<u8>> {
    let (w, h) = (usize::from(decoded.width), usize::from(decoded.height));
    let mut screen = vec![0u8; w * h * 4];
    let mut shown = Vec::with_capacity(decoded.frames.len());
    for frame in &decoded.frames {
        let before = (frame.dispose == ::gif::DisposalMethod::Previous).then(|| screen.clone());
        let palette = frame
            .palette
            .as_deref()
            .or(decoded.global.as_deref())
            .unwrap_or_default();
        let (left, top) = (usize::from(frame.left), usize::from(frame.top));
        let (fw, fh) = (usize::from(frame.width), usize::from(frame.height));
        // The part of the frame on the canvas.
        let (xs, ys) = (
            0..fw.min(w.saturating_sub(left)),
            0..fh.min(h.saturating_sub(top)),
        );
        for y in ys.clone() {
            for x in xs.clone() {
                let index = frame.buffer[y * fw + x];
                if Some(index) == frame.transparent {
                    continue;
                }
                let at = ((top + y) * w + left + x) * 4;
                let color = &palette[usize::from(index) * 3..][..3];
                screen[at..at + 3].copy_from_slice(color);
                screen[at + 3] = 255;
            }
        }
        shown.push(screen.clone());
        match frame.dispose {
            // A frame wholly to the right of the canvas has no columns on it.
            ::gif::DisposalMethod::Background if !xs.is_empty() => {
                for y in ys {
                    let at = ((top + y) * w + left) * 4;
                    screen[at..at + xs.end * 4].fill(0);
                }
            }
            ::gif::DisposalMethod::Previous => {
                if let Some(before) = before {
                    screen = before;
                }
            }
            _ => {}
        }
    }
    shown
}

/// A rectangle on the canvas.
#[derive(Clone, Copy, PartialEq, Eq)]
struct Rect {
    left: usize,
    top: usize,
    width: usize,
    height: usize,
}

impl Rect {
    fn union(self, other: Rect) -> Rect {
        let (left, top) = (self.left.min(other.left), self.top.min(other.top));
        let right = (self.left + self.width).max(other.left + other.width);
        let bottom = (self.top + self.height).max(other.top + other.height);
        Rect {
            left,
            top,
            width: right - left,
            height: bottom - top,
        }
    }
}

/// The smallest rectangle around the pixels where `matches` is true; None when there are none.
fn bounds(w: usize, h: usize, matches: impl Fn(usize) -> bool) -> Option<Rect> {
    let (mut left, mut top, mut right, mut bottom) = (w, h, 0, 0);
    for y in 0..h {
        for x in 0..w {
            if matches(y * w + x) {
                left = left.min(x);
                right = right.max(x + 1);
                top = top.min(y);
                bottom = bottom.max(y + 1);
            }
        }
    }
    (right > 0).then(|| Rect {
        left,
        top,
        width: right - left,
        height: bottom - top,
    })
}

fn pixel(rgba: &[u8], i: usize) -> u32 {
    u32::from_be_bytes(rgba[i * 4..i * 4 + 4].try_into().expect("4 bytes"))
}

fn opaque(color: u32) -> bool {
    color & 0xFF != 0
}

/// The palette every rebuilt frame shares, when the opaque colors of every frame fit in 255
/// entries: sorted, with the transparent entry after them.
fn global_palette<'a>(shown: impl Iterator<Item = Cow<'a, [u8]>>) -> Option<Vec<u32>> {
    let mut colors = std::collections::BTreeSet::new();
    for frame in shown {
        for &color in frame.as_chunks::<4>().0 {
            let color = u32::from_be_bytes(color);
            if opaque(color) && colors.insert(color) && colors.len() > 255 {
                return None;
            }
        }
    }
    Some(colors.into_iter().collect())
}

/// One rebuilt frame: the pixels of `rect` that `now` shows, over the canvas as `before` shows
/// it. A pixel that does not change is transparent; every other pixel is opaque in `now`. With
/// no `global` palette, the frame gets one of its own. None when the changed pixels have more
/// than 255 colors.
fn rebuilt_frame(
    w: usize,
    before: &[u8],
    now: &[u8],
    rect: Rect,
    global: Option<&HashMap<u32, u8>>,
    delay: u16,
) -> Option<::gif::Frame<'static>> {
    let changed = |i: usize| pixel(before, i) != pixel(now, i);
    let mut local: HashMap<u32, u8> = HashMap::new();
    let mut indices = Vec::with_capacity(rect.width * rect.height);
    let mut colors: Vec<u32> = Vec::new();
    // The transparent index goes after the colors; it is known only once they are.
    const CLEAR: u16 = 256;
    let mut wide: Vec<u16> = Vec::with_capacity(rect.width * rect.height);
    for y in rect.top..rect.top + rect.height {
        for x in rect.left..rect.left + rect.width {
            let i = y * w + x;
            if !changed(i) {
                wide.push(CLEAR);
                continue;
            }
            let color = pixel(now, i);
            let index = match global {
                Some(global) => *global.get(&color)?,
                None => *local.entry(color).or_insert_with(|| {
                    colors.push(color);
                    (colors.len() - 1).min(255) as u8
                }),
            };
            wide.push(u16::from(index));
        }
    }
    let (palette, clear) = match global {
        Some(global) => (None, global.len() as u8),
        None => {
            if colors.len() > 255 {
                return None;
            }
            let mut palette: Vec<u8> = colors
                .iter()
                .flat_map(|c| c.to_be_bytes()[..3].to_vec())
                .collect();
            palette.extend([0, 0, 0]);
            (Some(palette), colors.len() as u8)
        }
    };
    indices.extend(
        wide.into_iter()
            .map(|i| if i == CLEAR { clear } else { i as u8 }),
    );
    Some(::gif::Frame {
        delay,
        dispose: ::gif::DisposalMethod::Keep,
        transparent: Some(clear),
        left: rect.left as u16,
        top: rect.top as u16,
        width: rect.width as u16,
        height: rect.height as u16,
        palette,
        buffer: indices.into(),
        ..::gif::Frame::default()
    })
}

/// The candidate rebuilt from how each frame shows (`shown`, frame `n` of `delays.len()`, read
/// twice): each frame covers only what changed since the last, and is kept on the canvas. Where
/// a frame clears pixels the last one showed, the last one is disposed to the background, its
/// area grown to cover them, and the frame draws again what stays. None when a frame's changed
/// pixels have more than 255 colors and the frames share no palette.
fn rebuilt<'a>(
    width: u16,
    height: u16,
    delays: &[u16],
    mut shown: impl FnMut(usize) -> Cow<'a, [u8]>,
    extensions: &[Extension],
) -> Option<Vec<u8>> {
    let (w, h) = (usize::from(width), usize::from(height));
    let count = delays.len();
    let global = global_palette((0..count).map(&mut shown));
    let lookup: Option<HashMap<u32, u8>> = global.as_ref().map(|colors| {
        colors
            .iter()
            .enumerate()
            .map(|(i, &c)| (c, i as u8))
            .collect()
    });
    let clear_canvas = vec![0u8; w * h * 4];
    let mut frames: Vec<::gif::Frame<'static>> = Vec::with_capacity(count);
    let mut rects: Vec<Rect> = Vec::with_capacity(count);
    // What the canvas shows before the frame being made (the last frame as it shows), and
    // before the one made last.
    let mut before: Vec<u8> = clear_canvas.clone();
    let mut before_last: Vec<u8> = clear_canvas;
    for n in 0..count {
        let now = shown(n);
        let clears = |i: usize| opaque(pixel(&before, i)) && !opaque(pixel(&now, i));
        if let Some(cleared) = bounds(w, h, clears) {
            // The first frame starts on a clear canvas, so only a later one clears.
            let last = n - 1;
            let rect = rects[last].union(cleared);
            let mut frame = rebuilt_frame(
                w,
                &before_last,
                &before,
                rect,
                lookup.as_ref(),
                delays[last],
            )?;
            frame.dispose = ::gif::DisposalMethod::Background;
            frames[last] = frame;
            rects[last] = rect;
            for y in rect.top..rect.top + rect.height {
                before[(y * w + rect.left) * 4..(y * w + rect.left + rect.width) * 4].fill(0);
            }
        }
        let differs = |i: usize| pixel(&before, i) != pixel(&now, i);
        // A frame that changes nothing still shows for its delay: one unchanged pixel.
        let rect = bounds(w, h, differs).unwrap_or(Rect {
            left: 0,
            top: 0,
            width: 1,
            height: 1,
        });
        frames.push(rebuilt_frame(
            w,
            &before,
            &now,
            rect,
            lookup.as_ref(),
            delays[n],
        )?);
        rects.push(rect);
        before_last = std::mem::replace(&mut before, now.into_owned());
    }
    let global: Vec<u8> = global
        .map(|colors| {
            let mut palette: Vec<u8> = colors
                .iter()
                .flat_map(|c| c.to_be_bytes()[..3].to_vec())
                .collect();
            palette.extend([0, 0, 0]);
            palette
        })
        .unwrap_or_default();
    write(width, height, &global, extensions, &frames)
}

/// Up to `count` indices spread over `0..len`, the first and the last among them.
fn sample(len: usize, count: usize) -> Vec<usize> {
    if len <= count {
        return (0..len).collect();
    }
    let mut picked: Vec<usize> = (0..count).map(|k| k * (len - 1) / (count - 1)).collect();
    picked.dedup();
    picked
}

fn as_rgba(rgba: &[u8]) -> &[RGBA] {
    let chunks = rgba.as_chunks::<4>().0;
    const { assert!(size_of::<RGBA>() == 4 && align_of::<RGBA>() == 1) };
    // SAFETY: RGBA is four u8 fields in r, g, b, a order (repr(C)), with the size and
    // alignment of [u8; 4], so the pixels are viewed in place rather than copied.
    unsafe { std::slice::from_raw_parts(chunks.as_ptr().cast::<RGBA>(), chunks.len()) }
}

/// A libimagequant progress callback that stops it when the search is cancelled.
fn stop_when_cancelled(
    deadline: &Deadline,
) -> impl Fn(f32) -> imagequant::ControlFlow + Send + Sync + 'static {
    let cancellation = deadline.cancellation();
    move |_| {
        if cancellation.is_cancelled() {
            imagequant::ControlFlow::Break
        } else {
            imagequant::ControlFlow::Continue
        }
    }
}

/// A palette of at most `colors` opaque colors for every frame, from libimagequant over the
/// sampled frames. None when it fails or the search is cancelled.
fn lossy_palette(
    width: u16,
    height: u16,
    shown: &[Vec<u8>],
    colors: u32,
    deadline: &Deadline,
) -> Option<Vec<[u8; 3]>> {
    let mut attr = imagequant::new();
    attr.set_progress_callback(stop_when_cancelled(deadline));
    attr.set_max_colors(colors).ok()?;
    attr.set_quality(0, 100).ok()?;
    let mut histogram = imagequant::Histogram::new(&attr);
    for &n in &sample(shown.len(), SAMPLED_FRAMES * 4) {
        let mut image = attr
            .new_image_borrowed(
                as_rgba(&shown[n]),
                usize::from(width),
                usize::from(height),
                0.0,
            )
            .ok()?;
        histogram.add_image(&attr, &mut image).ok()?;
    }
    let mut result = histogram.quantize(&attr).ok()?;
    let palette: Vec<[u8; 3]> = result
        .palette()
        .iter()
        .filter(|c| c.a >= 128)
        .map(|c| [c.r, c.g, c.b])
        .collect();
    (!palette.is_empty()).then_some(palette)
}

/// The color in `palette` nearest to `color`. `memo` keeps the nearest color of each color
/// found, from frame to frame.
fn nearest(color: [u8; 3], palette: &[[u8; 3]], memo: &mut HashMap<[u8; 3], [u8; 3]>) -> [u8; 3] {
    *memo.entry(color).or_insert_with(|| {
        let [r, g, b] = color;
        let distance = |c: &&[u8; 3]| {
            let d = |a: u8, b: u8| (i32::from(a) - i32::from(b)).pow(2);
            d(c[0], r) + d(c[1], g) + d(c[2], b)
        };
        *palette.iter().min_by_key(distance).expect("not empty")
    })
}

/// A frame in `palette`: every opaque pixel the nearest color in it, every clear one clear.
fn remap(frame: &[u8], palette: &[[u8; 3]], memo: &mut HashMap<[u8; 3], [u8; 3]>) -> Vec<u8> {
    frame
        .as_chunks::<4>()
        .0
        .iter()
        .flat_map(|&[r, g, b, a]| {
            if a == 0 {
                return [0, 0, 0, 0];
            }
            let [r, g, b] = nearest([r, g, b], palette, memo);
            [r, g, b, 255]
        })
        .collect()
}

/// libimagequant's dithered remapping into a palette that stays as it is (#252): every color is
/// a fixed one, so each frame gets the same palette. A clear entry is fixed too, so clear pixels
/// map to it exactly and pass no error on to their neighbors.
struct Ditherer {
    attr: imagequant::Attributes,
    result: imagequant::QuantizationResult,
    palette: Vec<[u8; 3]>,
    /// The nearest palette color of each opaque color libimagequant maps to the clear entry.
    memo: HashMap<[u8; 3], [u8; 3]>,
    width: usize,
    height: usize,
}

impl Ditherer {
    fn new(width: u16, height: u16, palette: &[[u8; 3]], deadline: &Deadline) -> Option<Self> {
        let attr = imagequant::new();
        let mut colors: Vec<RGBA> = palette
            .iter()
            .map(|&[r, g, b]| RGBA::new(r, g, b, 255))
            .collect();
        colors.push(RGBA::new(0, 0, 0, 0));
        let mut result = imagequant::QuantizationResult::from_palette(&attr, &colors, 0.0).ok()?;
        result.set_dithering_level(DITHERING_LEVEL).ok()?;
        result.set_progress_callback(stop_when_cancelled(deadline));
        Some(Self {
            attr,
            result,
            palette: palette.to_vec(),
            memo: HashMap::new(),
            width: usize::from(width),
            height: usize::from(height),
        })
    }

    /// `frame` dithered into the palette: every opaque pixel an opaque palette color, every
    /// clear one clear. An opaque pixel libimagequant maps to the clear entry gets the nearest
    /// color instead.
    fn remap(&mut self, frame: &[u8]) -> Option<Vec<u8>> {
        let mut image = self
            .attr
            .new_image_borrowed(as_rgba(frame), self.width, self.height, 0.0)
            .ok()?;
        let (colors, indices) = self.result.remapped(&mut image).ok()?;
        let pixels = frame.as_chunks::<4>().0.iter().zip(indices);
        Some(
            pixels
                .flat_map(|(&[r, g, b, a], index)| {
                    let c = colors[usize::from(index)];
                    if a == 0 {
                        [0, 0, 0, 0]
                    } else if c.a == 0 {
                        let [r, g, b] = nearest([r, g, b], &self.palette, &mut self.memo);
                        [r, g, b, 255]
                    } else {
                        [c.r, c.g, c.b, 255]
                    }
                })
                .collect(),
        )
    }
}

/// What came of one way to remap the frames into a palette.
enum Tried {
    /// Every sampled frame met the target, the lowest score given; the candidate is added.
    Met(f64),
    /// A sampled frame missed the target.
    Missed,
    /// A step failed: the remap or the rebuild. No candidate is added.
    Failed,
    /// The budget ran out or the search was cancelled.
    Stopped,
}

/// Scores the sampled frames as `remapped` makes them, and adds the rebuilt frames as a candidate
/// when every one meets `target`. `remapped` gives None when it fails or the search is cancelled.
#[allow(clippy::too_many_arguments)]
fn score_and_add_remapped(
    width: u16,
    height: u16,
    shown: &[Vec<u8>],
    delays: &[u16],
    extensions: &[Extension],
    target: f64,
    scorers: &[(Scorer, usize)],
    deadline: &Deadline,
    search: &mut Search,
    mut remapped: impl FnMut(&[u8]) -> Option<Vec<u8>>,
) -> Tried {
    let failed = || {
        if deadline.cancelled() {
            Tried::Stopped
        } else {
            Tried::Failed
        }
    };
    let mut lowest = f64::INFINITY;
    for (scorer, n) in scorers {
        let Some(frame) = remapped(&shown[*n]) else {
            return failed();
        };
        let Some(score) = scorer.score_rgba(&frame, deadline) else {
            return Tried::Stopped;
        };
        lowest = lowest.min(score);
    }
    if lowest < target {
        return Tried::Missed;
    }
    if deadline.stop_if_cancelled() {
        return Tried::Stopped;
    }
    // After a failed remap the result is thrown away: the frames are no longer remapped, and
    // the rebuild goes on with them as they are.
    let mut remap_failed = false;
    let frame = |n: usize| {
        let remapped = if remap_failed {
            None
        } else {
            remapped(&shown[n])
        };
        match remapped {
            Some(frame) => Cow::Owned(frame),
            None => {
                remap_failed = true;
                Cow::Borrowed(shown[n].as_slice())
            }
        }
    };
    match rebuilt(width, height, delays, frame, extensions) {
        _ if remap_failed => failed(),
        Some(bytes) => {
            search.candidates.push(Candidate {
                bytes,
                score: lowest,
            });
            Tried::Met(lowest)
        }
        None => Tried::Failed,
    }
}

/// Adds the lossy candidates: the rebuilt frames in one palette of fewer and fewer colors, each
/// while every sampled frame meets `target`, with every pixel the nearest color, and dithered
/// (#252). Stops at the first palette where the nearest colors miss and the dithered try misses
/// or fails, and when the budget runs out or the search is cancelled. A dithered try that fails
/// after the nearest colors met goes without its candidate, and the search goes on.
#[allow(clippy::too_many_arguments)]
fn lossy(
    width: u16,
    height: u16,
    shown: &[Vec<u8>],
    delays: &[u16],
    extensions: &[Extension],
    target: f64,
    deadline: &Deadline,
    search: &mut Search,
) {
    let mut scorers = Vec::new();
    for n in sample(shown.len(), SAMPLED_FRAMES) {
        match Scorer::for_rgba(
            &shown[n],
            u32::from(width),
            u32::from(height),
            None,
            deadline,
        ) {
            Some(scorer) => scorers.push((scorer, n)),
            None => return,
        }
    }
    let score_and_add =
        |search: &mut Search, remapped: &mut dyn FnMut(&[u8]) -> Option<Vec<u8>>| {
            score_and_add_remapped(
                width, height, shown, delays, extensions, target, &scorers, deadline, search,
                remapped,
            )
        };
    for colors in LOSSY_COLORS {
        if deadline.stop_if_cancelled() || !deadline.allows(std::time::Duration::ZERO) {
            return;
        }
        let Some(palette) = lossy_palette(width, height, shown, colors, deadline) else {
            search.encode_failed = !deadline.cancelled();
            return;
        };
        let mut memo = HashMap::new();
        let nearest_outcome =
            score_and_add(search, &mut |frame| Some(remap(frame, &palette, &mut memo)));
        match nearest_outcome {
            Tried::Stopped => return,
            Tried::Failed => {
                search.encode_failed = true;
                return;
            }
            // At 100 the frames are as they were: every color is in the palette, so dithering
            // changes nothing.
            Tried::Met(score) if score >= 100.0 => continue,
            _ => {}
        }
        if deadline.stop_if_cancelled() || !deadline.allows(std::time::Duration::ZERO) {
            return;
        }
        let dithered_outcome = match Ditherer::new(width, height, &palette, deadline) {
            Some(mut ditherer) => score_and_add(search, &mut |frame| ditherer.remap(frame)),
            None => Tried::Failed,
        };
        match (nearest_outcome, dithered_outcome) {
            (_, Tried::Stopped) | (Tried::Missed, Tried::Missed | Tried::Failed) => return,
            _ => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{Deadline, Ditherer};

    /// An opaque pixel far from every palette color, where libimagequant may pick the fixed
    /// clear entry, still comes out as an opaque palette color; a clear one stays clear (#252).
    #[test]
    fn a_dithered_opaque_pixel_is_an_opaque_palette_color() {
        let palette = [[255, 255, 255], [250, 240, 230]];
        let mut frame = Vec::new();
        for x in 0..64u8 {
            let a = if x % 5 == 0 { 0 } else { 255 };
            frame.extend([x, x / 2, x / 3, a]);
        }
        let deadline = Deadline::new(None);
        let mut ditherer = Ditherer::new(8, 8, &palette, &deadline).expect("a ditherer");

        let remapped = ditherer.remap(&frame).expect("the frame dithers");

        let pixels = frame.as_chunks::<4>().0.iter();
        for (n, (&[.., a], &[r, g, b, out_a])) in
            pixels.zip(remapped.as_chunks::<4>().0).enumerate()
        {
            if a == 0 {
                assert_eq!(out_a, 0, "pixel {n}");
            } else {
                assert_eq!(out_a, 255, "pixel {n}");
                assert!(palette.contains(&[r, g, b]), "pixel {n}: {r} {g} {b}");
            }
        }
    }
}
