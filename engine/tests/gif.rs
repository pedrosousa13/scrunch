//! Shrinking GIFs (#131): every frame, its delay, the loop count and transparency stay. The
//! fixtures are made here with the gif crate's encoder, and outputs are played back with the gif
//! crate's decoder and a compositor of the tests' own, not the engine's.
mod common;

use common::{Rgba, contains, ssimulacra2_alpha, xmp};
use scrunch_engine::{
    BALANCED_SCORE, EngineError, GIF_MAX_FRAMES, ImageFormat, MetadataPolicy, OptimizeOptions,
    OptimizeResult, Quality, SMALLEST_SCORE, UnchangedReason, optimize, optimize_fast,
};

const WIDTH: u16 = 48;
const HEIGHT: u16 = 32;
const DELAYS: [u16; 6] = [5, 10, 15, 20, 25, 30];
const COMMENT: &[u8] = b"Made with the test camera";

fn options(quality: Quality) -> OptimizeOptions {
    OptimizeOptions {
        quality,
        ..OptimizeOptions::default()
    }
}

fn shrink(input: &[u8], options: OptimizeOptions) -> OptimizeResult {
    optimize(input.to_vec(), options).expect("the GIF shrinks")
}

/// One frame of a fixture: its place on the canvas, RGBA pixels (alpha 0 or 255), delay and
/// disposal.
struct Frame {
    left: u16,
    top: u16,
    width: u16,
    height: u16,
    rgba: Vec<u8>,
    delay: u16,
    dispose: gif::DisposalMethod,
    interlaced: bool,
}

/// A GIF as a naive encoder writes it: every frame with a local palette of its own colors.
/// `extensions` are written before the first frame, as (label, sub-blocks).
fn encode(frames: &[Frame], extensions: &[(u8, Vec<Vec<u8>>)]) -> Vec<u8> {
    let mut out = Vec::new();
    {
        let mut encoder = gif::Encoder::new(&mut out, WIDTH, HEIGHT, &[]).unwrap();
        for (label, blocks) in extensions {
            let blocks: Vec<&[u8]> = blocks.iter().map(Vec::as_slice).collect();
            encoder
                .write_raw_extension(gif::AnyExtension(*label), &blocks)
                .unwrap();
        }
        for frame in frames {
            let mut colors: Vec<[u8; 3]> = Vec::new();
            let mut transparent = None;
            let indices: Vec<u8> = frame
                .rgba
                .chunks(4)
                .map(|p| {
                    if p[3] == 0 {
                        return 255;
                    }
                    let color = [p[0], p[1], p[2]];
                    let index = colors.iter().position(|c| *c == color).unwrap_or_else(|| {
                        colors.push(color);
                        colors.len() - 1
                    });
                    index as u8
                })
                .collect();
            assert!(colors.len() < 255, "a fixture frame has at most 254 colors");
            let indices = if indices.contains(&255) {
                let clear = colors.len() as u8;
                colors.push([0, 0, 0]);
                transparent = Some(clear);
                indices
                    .into_iter()
                    .map(|i| if i == 255 { clear } else { i })
                    .collect()
            } else {
                indices
            };
            let rows = frame.height as usize;
            let row = frame.width as usize;
            // Interlaced frames store their rows in four passes: every 8th from 0, every 8th
            // from 4, every 4th from 2, every 2nd from 1.
            let indices = if frame.interlaced {
                [(0, 8), (4, 8), (2, 4), (1, 2)]
                    .iter()
                    .flat_map(|&(start, step)| (start..rows).step_by(step))
                    .flat_map(|y| indices[y * row..(y + 1) * row].to_vec())
                    .collect()
            } else {
                indices
            };
            let gif_frame = gif::Frame {
                delay: frame.delay,
                dispose: frame.dispose,
                transparent,
                left: frame.left,
                top: frame.top,
                width: frame.width,
                height: frame.height,
                interlaced: frame.interlaced,
                palette: Some(colors.concat()),
                buffer: indices.into(),
                ..gif::Frame::default()
            };
            encoder.write_frame(&gif_frame).unwrap();
        }
    }
    out
}

/// The NETSCAPE2.0 application extension: loop `count` times, 0 forever.
fn netscape_loop(count: u16) -> (u8, Vec<Vec<u8>>) {
    let [lo, hi] = count.to_le_bytes();
    (0xFF, vec![b"NETSCAPE2.0".to_vec(), vec![1, lo, hi]])
}

fn comment() -> (u8, Vec<Vec<u8>>) {
    (0xFE, vec![COMMENT.to_vec()])
}

/// An XMP application extension ("XMP DataXMP"), as Photoshop writes one.
fn xmp_extension(gps: bool) -> (u8, Vec<Vec<u8>>) {
    (0xFF, vec![b"XMP DataXMP".to_vec(), xmp(gps)])
}

/// A static background of 96 colors.
fn background(x: usize, y: usize) -> [u8; 4] {
    [(x / 4 * 20) as u8, (y / 4 * 30) as u8, 100, 255]
}

/// The full canvas: the background with an 8x8 square at `square_x`, red, or clear.
fn canvas(square_x: usize, clear_square: bool) -> Vec<u8> {
    let (w, h) = (WIDTH as usize, HEIGHT as usize);
    (0..w * h)
        .flat_map(|i| {
            let (x, y) = (i % w, i / w);
            if (square_x..square_x + 8).contains(&x) && (8..16).contains(&y) {
                if clear_square {
                    [0, 0, 0, 0]
                } else {
                    [220, 30, 40, 255]
                }
            } else {
                background(x, y)
            }
        })
        .collect()
}

fn full(rgba: Vec<u8>, delay: u16, dispose: gif::DisposalMethod) -> Frame {
    Frame {
        left: 0,
        top: 0,
        width: WIDTH,
        height: HEIGHT,
        rgba,
        delay,
        dispose,
        interlaced: false,
    }
}

/// Six frames of a red square moving over a still background, written naively: whole frames.
/// The third frame is disposed to the background, so the fourth shows a clear square through
/// its transparent pixels; the sixth is a small frame over part of the canvas.
fn animation(extensions: &[(u8, Vec<Vec<u8>>)]) -> Vec<u8> {
    use gif::DisposalMethod::{Background, Keep};
    let mut frames: Vec<Frame> = (0..5)
        .map(|i| {
            let dispose = if i == 2 { Background } else { Keep };
            full(canvas(6 * i, i == 3), DELAYS[i], dispose)
        })
        .collect();
    let small: Vec<u8> = (0..12 * 10)
        .flat_map(|i| [10, 200, (i * 2) as u8, 255])
        .collect();
    frames.push(Frame {
        left: 30,
        top: 20,
        width: 12,
        height: 10,
        rgba: small,
        delay: DELAYS[5],
        dispose: Keep,
        interlaced: false,
    });
    encode(&frames, extensions)
}

fn animated() -> Vec<u8> {
    animation(&[netscape_loop(3), comment(), xmp_extension(false)])
}

/// A GIF played back: its canvas size, each frame as it shows on the canvas, its delay, and the
/// loop count.
struct Played {
    width: usize,
    height: usize,
    frames: Vec<Vec<u8>>,
    delays: Vec<u16>,
    repeat: gif::Repeat,
}

/// Plays a GIF back with the gif crate's decoder: each frame drawn over the canvas, and then
/// disposed of as it says. The canvas starts clear, and a frame disposed to the background
/// leaves its area clear, as browsers show it.
fn play(bytes: &[u8]) -> Played {
    let mut options = gif::DecodeOptions::new();
    options.set_color_output(gif::ColorOutput::RGBA);
    let mut decoder = options.read_info(bytes).expect("the GIF header decodes");
    let (w, h) = (decoder.width() as usize, decoder.height() as usize);
    let mut screen = vec![0u8; w * h * 4];
    let (mut frames, mut delays) = (Vec::new(), Vec::new());
    while let Some(frame) = decoder.read_next_frame().expect("the GIF frame decodes") {
        let before = screen.clone();
        let (left, top) = (frame.left as usize, frame.top as usize);
        let (fw, fh) = (frame.width as usize, frame.height as usize);
        let inside = |x: usize, y: usize| left + x < w && top + y < h;
        for y in 0..fh {
            for x in 0..fw {
                let pixel = &frame.buffer[(y * fw + x) * 4..][..4];
                if pixel[3] != 0 && inside(x, y) {
                    let at = ((top + y) * w + left + x) * 4;
                    screen[at..at + 4].copy_from_slice(pixel);
                }
            }
        }
        frames.push(screen.clone());
        delays.push(frame.delay);
        match frame.dispose {
            gif::DisposalMethod::Background => {
                for y in 0..fh {
                    for x in 0..fw {
                        if inside(x, y) {
                            let at = ((top + y) * w + left + x) * 4;
                            screen[at..at + 4].fill(0);
                        }
                    }
                }
            }
            gif::DisposalMethod::Previous => screen = before,
            _ => {}
        }
    }
    Played {
        width: w,
        height: h,
        frames,
        delays,
        repeat: decoder.repeat(),
    }
}

/// Asserts that every frame of `output` played back scores at least `target` against the same
/// frame of `input`, and that both play the same number of frames.
fn assert_every_frame_meets(input: &[u8], output: &[u8], target: f64, label: &str) {
    let (played, original) = (play(output), play(input));
    assert_eq!(played.frames.len(), original.frames.len(), "{label}");
    let rgba = |pixels: &Vec<u8>| Rgba {
        width: played.width,
        height: played.height,
        pixels: pixels.clone(),
    };
    for (n, (frame, reference)) in played.frames.iter().zip(&original.frames).enumerate() {
        let score = ssimulacra2_alpha(&rgba(reference), &rgba(frame));
        assert!(score >= target, "{label}, frame {n}: {score} < {target}");
    }
}

#[test]
fn an_animated_gif_keeps_its_frames_delays_and_loop_count() {
    let input = animated();

    for quality in [Quality::Lossless, Quality::Balanced, Quality::Smallest] {
        let result = shrink(&input, options(quality));

        assert_eq!(result.report.format, ImageFormat::Gif);
        assert!(result.bytes.starts_with(b"GIF8"), "{quality:?}");
        let (played, original) = (play(&result.bytes), play(&input));
        assert_eq!(played.frames.len(), 6, "{quality:?}");
        assert_eq!(played.delays, DELAYS, "{quality:?}");
        assert_eq!(played.repeat, gif::Repeat::Finite(3), "{quality:?}");
        assert_eq!(original.repeat, gif::Repeat::Finite(3));
    }
}

#[test]
fn at_lossless_every_frame_is_pixel_identical() {
    let input = animated();

    let result = shrink(&input, options(Quality::Lossless));

    assert!(result.report.changed);
    assert!(result.bytes.len() < input.len());
    assert_eq!(result.report.score, 100.0);
    assert_eq!(play(&result.bytes).frames, play(&input).frames);
    // The fourth frame shows a clear square, so the GIF has transparency.
    assert!(result.transparent);
}

#[test]
fn at_balanced_the_gif_is_smaller_and_meets_the_score_on_every_frame() {
    let input = animated();

    for (quality, target) in [
        (Quality::Balanced, BALANCED_SCORE),
        (Quality::Smallest, SMALLEST_SCORE),
    ] {
        let result = shrink(&input, options(quality));

        assert!(result.report.changed, "{quality:?}");
        assert!(result.bytes.len() < input.len(), "{quality:?}");
        assert_every_frame_meets(&input, &result.bytes, target, &format!("{quality:?}"));
    }
}

/// A GIF dithered into its palette, as most encoders write one, gets only the lossless saving
/// from undithered palettes: each fails the target. A dithered palette meets it (#252).
#[test]
fn at_balanced_a_dithered_gif_is_smaller_than_at_lossless_and_meets_the_score() {
    let (width, height) = (240, 160);
    let input = common::gradient_gif(width, height, 6, true);
    let lossless = shrink(&input, options(Quality::Lossless));

    let result = shrink(&input, options(Quality::Balanced));

    assert!(
        result.bytes.len() < lossless.bytes.len(),
        "{} >= {}",
        result.bytes.len(),
        lossless.bytes.len()
    );
    assert_eq!(play(&result.bytes).frames.len(), 6);
    assert_every_frame_meets(&input, &result.bytes, BALANCED_SCORE, "Balanced");
}

/// The app tests' animated.gif, which ImageIO dithers into its palette, meets the Balanced
/// target on every frame it plays, not only on the frames the search scores (#252).
#[test]
fn at_balanced_the_imageio_gif_meets_the_score_on_every_frame() {
    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../app/Tests/ScrunchCoreTests/Fixtures/animated.gif");
    let input = std::fs::read(path).expect("the app tests' animated.gif");

    let result = shrink(&input, options(Quality::Balanced));

    assert!(result.bytes.len() <= input.len());
    assert_every_frame_meets(&input, &result.bytes, BALANCED_SCORE, "Balanced");
}

#[test]
fn a_gif_with_one_interlaced_frame_stays_pixel_identical() {
    let frame = Frame {
        interlaced: true,
        ..full(canvas(20, false), 0, gif::DisposalMethod::Keep)
    };
    let input = encode(&[frame], &[comment()]);

    let result = shrink(&input, options(Quality::Lossless));

    let (played, original) = (play(&result.bytes), play(&input));
    assert_eq!(played.frames.len(), 1);
    assert_eq!(played.frames, original.frames);
    assert!(!result.transparent);
}

#[test]
fn a_gif_nothing_shrinks_stays_as_it_is() {
    let once = shrink(&animated(), options(Quality::Lossless)).bytes;

    let again = shrink(&once, options(Quality::Lossless));

    assert!(!again.report.changed);
    assert_eq!(again.bytes, once);
    assert_eq!(
        again.report.unchanged_reason,
        Some(UnchangedReason::AlreadyOptimal)
    );
}

#[test]
fn the_metadata_policy_removes_comments_and_application_data_but_never_the_loop() {
    let input = animation(&[netscape_loop(0), comment(), xmp_extension(true)]);
    let with = |remove_location, keep_other| OptimizeOptions {
        metadata: MetadataPolicy {
            remove_location,
            keep_other,
        },
        ..options(Quality::Lossless)
    };

    let default = shrink(&input, with(true, false)).bytes;
    let keep_all = shrink(&input, with(false, true)).bytes;
    let keep_other = shrink(&input, with(true, true)).bytes;

    assert!(!contains(&default, COMMENT));
    assert!(!contains(&default, b"XMP DataXMP"));
    assert!(contains(&default, b"NETSCAPE2.0"));
    assert_eq!(play(&default).repeat, gif::Repeat::Infinite);
    assert!(contains(&keep_all, COMMENT));
    assert!(contains(&keep_all, b"XMP DataXMP"));
    // The XMP holds a location, so it goes with the location.
    assert!(contains(&keep_other, COMMENT));
    assert!(!contains(&keep_other, b"XMP DataXMP"));
    assert!(contains(&keep_other, b"NETSCAPE2.0"));
}

/// A location marker split over two sub-blocks, each as a writer may split it: a comment at the
/// 255-byte boundary, XMP whose length bytes are part of its text (a sub-block's length is the
/// "P"), and XMP split at the 255-byte boundary as plain data.
#[test]
fn a_location_split_over_sub_blocks_goes_with_the_location() {
    let ends_in_g = |n: usize| [vec![b' '; n - 1], b"G".to_vec()].concat();
    let split_comment = (0xFE, vec![ends_in_g(255), b"PS: 38,43N".to_vec()]);
    let xmp_text = |rest: Vec<u8>| (0xFF, vec![b"XMP DataXMP".to_vec(), ends_in_g(255), rest]);
    let in_length = xmp_text([b"S".to_vec(), vec![b' '; usize::from(b'P') - 1]].concat());
    let in_data = xmp_text(b"PSLatitude".to_vec());
    let policy = OptimizeOptions {
        metadata: MetadataPolicy {
            remove_location: true,
            keep_other: true,
        },
        ..options(Quality::Lossless)
    };

    for (extension, mark) in [
        (split_comment, b"38,43N".as_slice()),
        (in_length, b"XMP DataXMP"),
        (in_data, b"XMP DataXMP"),
    ] {
        let input = animation(&[netscape_loop(0), extension]);
        assert!(contains(&input, mark));

        let output = shrink(&input, policy.clone()).bytes;

        assert!(
            !contains(&output, mark),
            "{}",
            String::from_utf8_lossy(mark)
        );
        assert!(contains(&output, b"NETSCAPE2.0"));
    }
}

#[test]
fn a_cut_short_gif_is_an_error() {
    let input = animated();

    // Cut in a frame's data, and before the empty sub-block that ends the last frame.
    for end in [input.len() / 2, input.len() - 2] {
        let result = optimize(input[..end].to_vec(), options(Quality::Balanced));

        assert!(
            matches!(result, Err(EngineError::InvalidGif { .. })),
            "{end}"
        );
    }
}

/// A GIF that ends after its last frame, without the trailer, is read as the gif crate reads it.
#[test]
fn a_gif_without_its_trailer_shrinks() {
    let whole = animated();
    assert_eq!(whole.last(), Some(&0x3B));

    let result = shrink(&whole[..whole.len() - 1], options(Quality::Lossless));

    assert!(result.report.changed);
    assert_eq!(play(&result.bytes).frames, play(&whole).frames);
}

/// A frame disposed to the previous canvas: the next frame shows over the canvas as it was
/// before that frame.
#[test]
fn a_frame_disposed_to_the_previous_canvas_stays_pixel_identical() {
    use gif::DisposalMethod::{Keep, Previous};
    let patch = |left, top, dispose| Frame {
        left,
        top,
        width: 12,
        height: 10,
        rgba: (0..12 * 10)
            .flat_map(|i| [200, (i * 2) as u8, 10, 255])
            .collect(),
        delay: 10,
        dispose,
        interlaced: false,
    };
    let frames = [
        full(canvas(0, false), 10, Keep),
        patch(4, 4, Previous),
        patch(20, 10, Previous),
        patch(30, 20, Keep),
        full(canvas(12, true), 10, Previous),
        patch(2, 2, Keep),
    ];
    let input = encode(&frames, &[]);

    let result = shrink(&input, options(Quality::Lossless));

    let (played, original) = (play(&result.bytes), play(&input));
    assert_eq!(played.frames.len(), 6);
    assert_eq!(played.frames, original.frames);
}

#[test]
fn the_fast_tier_leaves_a_gif_as_it_is() {
    let input = animated();

    let result = optimize_fast(input.clone(), MetadataPolicy::default(), false).unwrap();

    assert!(!result.report.changed);
    assert_eq!(result.bytes, input);
    assert_eq!(result.report.format, ImageFormat::Gif);
}

/// A frame partly or wholly outside the canvas shows only where it is on the canvas, and is
/// disposed of there; found by fuzzing.
#[test]
fn a_frame_outside_the_canvas_is_clipped() {
    use gif::DisposalMethod::{Background, Keep};
    let patch = |left, top, dispose| Frame {
        left,
        top,
        width: 12,
        height: 10,
        rgba: (0..12 * 10)
            .flat_map(|i| [200, (i * 2) as u8, 10, 255])
            .collect(),
        delay: 10,
        dispose,
        interlaced: false,
    };
    let frames = [
        full(canvas(0, false), 10, Keep),
        patch(2000, 2, Background),
        patch(WIDTH - 6, HEIGHT - 4, Background),
        full(canvas(12, false), 10, Keep),
    ];
    let input = encode(&frames, &[]);

    for quality in [Quality::Lossless, Quality::Smallest] {
        let result = shrink(&input, options(quality));

        let played = play(&result.bytes);
        assert_eq!(played.frames.len(), 4);
        if quality == Quality::Lossless {
            assert_eq!(played.frames, play(&input).frames);
        }
    }
}

/// A canvas 0 pixels high shows nothing, but its frames still stay; found by fuzzing.
#[test]
fn a_gif_with_an_empty_canvas_keeps_its_frames() {
    let mut input = Vec::new();
    {
        let mut encoder = gif::Encoder::new(&mut input, 8, 0, &[]).unwrap();
        for delay in [10, 20] {
            let frame = gif::Frame {
                delay,
                width: 2,
                height: 2,
                palette: Some(vec![255, 0, 0, 0, 0, 255]),
                buffer: vec![0, 1, 1, 0].into(),
                ..gif::Frame::default()
            };
            encoder.write_frame(&frame).unwrap();
        }
    }

    for quality in [Quality::Lossless, Quality::Smallest] {
        let result = shrink(&input, options(quality));

        assert_eq!(play(&result.bytes).delays, [10, 20]);
    }
}

/// A 1 x 1 GIF of `frames` frames of 1 pixel each, black and white in turn, then one frame whose
/// pixel is index 2, outside the palette of 2 colors, when `bad_frame` is set.
fn tiny_frames(frames: usize, bad_frame: bool) -> Vec<u8> {
    let mut out = Vec::new();
    {
        let mut encoder = gif::Encoder::new(&mut out, 1, 1, &[0, 0, 0, 255, 255, 255]).unwrap();
        let indices = (0..frames)
            .map(|n| (n % 2) as u8)
            .chain(bad_frame.then_some(2));
        for index in indices {
            let frame = gif::Frame {
                delay: 2,
                width: 1,
                height: 1,
                buffer: vec![index].into(),
                ..gif::Frame::default()
            };
            encoder.write_frame(&frame).unwrap();
        }
    }
    out
}

/// An 8 x 8 GIF, the smallest the score takes, of `frames` frames, each in stripes of black and
/// white, flipped from frame to frame, under a top row of grays 1 and 2, also flipped. The
/// global palette has all 256 grays.
fn stripes(frames: usize) -> Vec<u8> {
    let palette: Vec<u8> = (0..=255).flat_map(|gray| [gray; 3]).collect();
    let pixel = |n: usize, p: usize| match p {
        0..8 => 1 + ((n + p) % 2) as u8,
        _ if (n + p).is_multiple_of(2) => 0,
        _ => 255,
    };
    let mut out = Vec::new();
    {
        let mut encoder = gif::Encoder::new(&mut out, 8, 8, &palette).unwrap();
        for n in 0..frames {
            let frame = gif::Frame {
                delay: 2,
                width: 8,
                height: 8,
                buffer: (0..64).map(|p| pixel(n, p)).collect(),
                ..gif::Frame::default()
            };
            encoder.write_frame(&frame).unwrap();
        }
    }
    out
}

/// A frame costs about 15 bytes of file but much more memory once decoded, so a GIF of more
/// frames than the limit is too large, however few pixels they have. The decoder stops at the
/// frame past the limit: a bad frame after it is never read, or the error would be InvalidGif
/// (#311).
#[test]
fn a_gif_past_the_frame_limit_stops_before_its_later_frames() {
    let input = tiny_frames(GIF_MAX_FRAMES + 1, true);

    let result = optimize(input, options(Quality::Lossless));

    assert!(
        matches!(result, Err(EngineError::ImageTooLarge { .. })),
        "{:?}",
        result.as_ref().err()
    );
}

/// A GIF of as many frames as the limit still decodes and its candidates run (#311): at
/// Lossless its palette is trimmed to the 4 grays it uses, and at Balanced a lossy candidate is
/// the output, with every frame. The lossless frames must keep the dark grays, and each frame
/// changes them, so a lossy candidate of 2 colors, black for them, is about 4 bytes a frame
/// smaller.
#[test]
fn a_gif_of_frames_up_to_the_limit_shrinks() {
    let input = stripes(GIF_MAX_FRAMES);

    let lossless = shrink(&input, options(Quality::Lossless));
    let balanced = shrink(&input, options(Quality::Balanced));

    for (result, label) in [(&lossless, "Lossless"), (&balanced, "Balanced")] {
        assert!(result.report.changed, "{label}: {:?}", result.report);
        assert_eq!(play(&result.bytes).delays.len(), GIF_MAX_FRAMES, "{label}");
    }
    assert!(balanced.report.score < 100.0, "{:?}", balanced.report);
}
