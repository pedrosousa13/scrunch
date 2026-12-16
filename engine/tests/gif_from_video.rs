//! A video converted to a GIF (#126): the decoder helper decodes the frames the plan asks for
//! (`gif_plan`), and the engine encodes them with gifski (`GifEncoder`). The frames here are
//! synthetic; the GIF is played back with the gif crate's decoder, not the engine's.

use scrunch_engine::{GifEncoder, Quality, gif_plan};

/// A frame of `width` x `height` with a dark square whose place moves with `index`, so no two
/// frames are the same and gifski keeps every one.
fn frame(width: u32, height: u32, index: usize) -> Vec<u8> {
    let (w, h) = (width as usize, height as usize);
    let mut rgba = Vec::with_capacity(w * h * 4);
    let left = (index * 13) % (w - 40);
    for y in 0..h {
        for x in 0..w {
            let inside = (left..left + 40).contains(&x) && (100..140).contains(&y);
            let shade = if inside { 20 } else { (x * 255 / w) as u8 };
            rgba.extend_from_slice(&[shade, (y * 255 / h) as u8, 180, 255]);
        }
    }
    rgba
}

struct Played {
    width: u16,
    height: u16,
    frames: usize,
    /// The sum of the frame delays, in seconds.
    duration: f64,
    repeat: gif::Repeat,
}

fn play(bytes: &[u8]) -> Played {
    let mut decoder = gif::DecodeOptions::new()
        .read_info(bytes)
        .expect("the GIF header decodes");
    let (mut frames, mut centiseconds) = (0, 0u64);
    while let Some(frame) = decoder.read_next_frame().expect("the GIF frame decodes") {
        frames += 1;
        centiseconds += u64::from(frame.delay);
    }
    Played {
        width: decoder.width(),
        height: decoder.height(),
        frames,
        duration: centiseconds as f64 / 100.0,
        repeat: decoder.repeat(),
    }
}

#[test]
fn forty_five_frames_over_three_seconds_make_a_gif_that_loops_forever_for_three_seconds() {
    let encoder = GifEncoder::new(800, 450, Quality::Balanced).expect("the encoder starts");
    for index in 0..45 {
        let timestamp = index as f64 / 15.0;
        encoder
            .add_frame(frame(800, 450, index), timestamp)
            .expect("the frame is taken");
    }
    let gif = encoder.finish().expect("the GIF is written");

    let played = play(&gif);
    assert_eq!((played.width, played.height), (800, 450));
    assert_eq!(played.repeat, gif::Repeat::Infinite);
    assert!(
        (played.duration - 3.0).abs() <= 1.0 / 15.0,
        "the GIF plays {} s",
        played.duration
    );
    assert!(
        (40..=45).contains(&played.frames),
        "{} frames",
        played.frames
    );
}

#[test]
fn a_frame_of_another_size_is_refused() {
    let encoder = GifEncoder::new(800, 450, Quality::Balanced).expect("the encoder starts");
    assert!(encoder.add_frame(frame(640, 360, 0), 0.0).is_err());
}

#[test]
fn a_gif_with_no_frames_is_an_error() {
    let encoder = GifEncoder::new(800, 450, Quality::Smallest).expect("the encoder starts");
    assert!(encoder.finish().is_err());
}

#[test]
fn an_encoder_dropped_before_it_finishes_gives_nothing_and_does_not_hang() {
    let encoder = GifEncoder::new(320, 180, Quality::Balanced).expect("the encoder starts");
    for index in 0..5 {
        encoder
            .add_frame(frame(320, 180, index), index as f64 / 15.0)
            .expect("the frame is taken");
    }
    drop(encoder);
}

#[test]
fn a_three_second_30_fps_full_hd_video_plans_45_frames_at_800_by_450() {
    let plan = gif_plan(1920, 1080, 3.0, 30.0).expect("a plan");

    assert_eq!((plan.width, plan.height), (800, 450));
    assert_eq!(plan.timestamps.len(), 45);
    assert_eq!(plan.timestamps[0], 0.0);
    assert!((plan.timestamps[1] - 1.0 / 15.0).abs() < 1e-9);
    assert!((plan.timestamps[44] - 44.0 / 15.0).abs() < 1e-9);
}

#[test]
fn a_10_fps_video_keeps_10_fps() {
    let plan = gif_plan(1920, 1080, 3.0, 10.0).expect("a plan");

    assert_eq!(plan.timestamps.len(), 30);
    assert!((plan.timestamps[1] - 0.1).abs() < 1e-9);
}

#[test]
fn a_small_video_is_not_upscaled() {
    let plan = gif_plan(640, 360, 2.0, 24.0).expect("a plan");

    assert_eq!((plan.width, plan.height), (640, 360));
    assert_eq!(plan.timestamps.len(), 30);
}

#[test]
fn a_portrait_video_gets_800_on_its_longest_side() {
    let plan = gif_plan(1080, 1920, 1.0, 30.0).expect("a plan");

    assert_eq!((plan.width, plan.height), (450, 800));
}

#[test]
fn a_video_with_no_duration_or_size_has_no_plan() {
    assert!(gif_plan(1920, 1080, 0.0, 30.0).is_err());
    assert!(gif_plan(1920, 1080, f64::NAN, 30.0).is_err());
    assert!(gif_plan(0, 1080, 3.0, 30.0).is_err());
}
