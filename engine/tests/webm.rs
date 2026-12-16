//! A video converted to WebM (#130): the decoder helper decodes the frames and the sound, and the
//! engine encodes them (`WebmEncoder`): AV1 with rav1e, Opus with libopus, in a WebM. The
//! frames and the sound here are synthetic. The WebM is read back with matroska-demuxer, not
//! with the engine's `read_webm`, except in the test of `read_webm` itself.

use std::io::Cursor;
use std::sync::Arc;

use matroska_demuxer::{Frame, MatroskaFile, TrackType};
use scrunch_engine::{Cancellation, EngineError, Quality, WebmEncoder, read_webm};

/// rav1e's fastest speed, so the tests finish quickly; the app uses a slower one.
const FAST: u8 = 10;

/// A frame of `width` x `height` with a dark square whose place moves with `index`.
fn frame(width: u32, height: u32, index: usize) -> Vec<u8> {
    let (w, h) = (width as usize, height as usize);
    let mut rgba = Vec::with_capacity(w * h * 4);
    let side = w / 10;
    let left = (index * 13) % (w - side);
    for y in 0..h {
        for x in 0..w {
            let inside = (left..left + side).contains(&x) && (h / 3..h / 3 + side).contains(&y);
            let shade = if inside { 20 } else { (x * 255 / w) as u8 };
            rgba.extend_from_slice(&[shade, (y * 255 / h) as u8, 180, 255]);
        }
    }
    rgba
}

/// `seconds` of a 440 Hz tone at 48 kHz, `channels` interleaved.
fn tone(seconds: f64, channels: usize) -> Vec<f32> {
    let frames = (seconds * 48_000.0).round() as usize;
    (0..frames)
        .flat_map(|i| {
            let sample = (i as f32 * 440.0 * std::f32::consts::TAU / 48_000.0).sin() * 0.3;
            std::iter::repeat_n(sample, channels)
        })
        .collect()
}

/// What a WebM holds, as matroska-demuxer reads it.
struct Read {
    doc_type: String,
    /// Each track's codec ID and type.
    tracks: Vec<(String, TrackType)>,
    width: u64,
    height: u64,
    audio_channels: Option<u64>,
    audio_rate: Option<f64>,
    duration: f64,
    video_frames: usize,
}

fn read(webm: &[u8]) -> Read {
    let mut file = MatroskaFile::open(Cursor::new(webm)).expect("the WebM opens");
    let tracks: Vec<_> = file
        .tracks()
        .iter()
        .map(|t| (t.codec_id().to_string(), t.track_type()))
        .collect();
    let video = file
        .tracks()
        .iter()
        .find(|t| t.track_type() == TrackType::Video)
        .expect("a video track");
    let (number, width, height) = (
        video.track_number().get(),
        video.video().expect("video settings").pixel_width().get(),
        video.video().expect("video settings").pixel_height().get(),
    );
    let audio = file
        .tracks()
        .iter()
        .find(|t| t.track_type() == TrackType::Audio)
        .and_then(|t| t.audio());
    let (audio_channels, audio_rate) = (
        audio.map(|a| a.channels().get()),
        audio.map(|a| a.sampling_frequency()),
    );
    let scale = file.info().timestamp_scale().get() as f64;
    let duration = file.info().duration().expect("a duration") * scale / 1e9;
    let doc_type = file.ebml_header().doc_type().to_string();
    let mut video_frames = 0;
    let mut frame = Frame::default();
    while file.next_frame(&mut frame).expect("the frame reads") {
        if frame.track == number {
            video_frames += 1;
        }
    }
    Read {
        doc_type,
        tracks,
        width,
        height,
        audio_channels,
        audio_rate,
        duration,
        video_frames,
    }
}

/// Encodes `frames` frames of `width` x `height` at 30 fps and, with `channels`, as long a tone.
fn encode(width: u32, height: u32, frames: usize, channels: Option<u8>) -> Vec<u8> {
    let encoder = WebmEncoder::with_speed(
        width,
        height,
        30.0,
        channels,
        Quality::Balanced,
        Cancellation::new(),
        FAST,
    )
    .expect("the encoder starts");
    if let Some(channels) = channels {
        let samples = tone(frames as f64 / 30.0, usize::from(channels));
        // In chunks, as the helper hands them over.
        for chunk in samples.chunks(4096 * usize::from(channels)) {
            encoder
                .add_audio(chunk.to_vec())
                .expect("the sound is taken");
        }
    }
    for index in 0..frames {
        encoder
            .add_frame(frame(width, height, index), index as f64 / 30.0)
            .expect("the frame is taken");
    }
    encoder.finish().expect("the WebM is written")
}

#[test]
fn five_seconds_of_1080p_with_sound_give_a_webm_of_av1_and_opus_as_long_and_as_large() {
    let webm = encode(1920, 1080, 150, Some(2));

    let read = read(&webm);
    assert_eq!(read.doc_type, "webm");
    assert_eq!(
        read.tracks,
        [
            ("V_AV1".to_string(), TrackType::Video),
            ("A_OPUS".to_string(), TrackType::Audio)
        ]
    );
    assert_eq!((read.width, read.height), (1920, 1080));
    assert_eq!(read.video_frames, 150);
    assert_eq!(read.audio_channels, Some(2));
    assert_eq!(read.audio_rate, Some(48_000.0));
    assert!(
        (read.duration - 5.0).abs() <= 1.0 / 30.0,
        "the WebM plays {} s",
        read.duration
    );
}

#[test]
fn a_video_with_no_sound_gives_a_webm_with_no_audio_track() {
    let webm = encode(320, 180, 30, None);

    let read = read(&webm);
    assert_eq!(read.tracks, [("V_AV1".to_string(), TrackType::Video)]);
    assert_eq!((read.width, read.height), (320, 180));
    assert!(
        (read.duration - 1.0).abs() <= 1.0 / 30.0,
        "{} s",
        read.duration
    );
}

/// Once cancelled, the encoder takes no more frames or sound and gives no WebM.
#[test]
fn a_cancelled_encode_stops_and_gives_nothing() {
    let cancellation = Cancellation::new();
    let encoder = WebmEncoder::with_speed(
        320,
        180,
        30.0,
        Some(1),
        Quality::Balanced,
        Arc::clone(&cancellation),
        FAST,
    )
    .expect("the encoder starts");
    for index in 0..10 {
        encoder
            .add_frame(frame(320, 180, index), index as f64 / 30.0)
            .expect("the frame is taken");
    }

    cancellation.cancel();

    assert!(matches!(
        encoder.add_frame(frame(320, 180, 10), 10.0 / 30.0),
        Err(EngineError::Cancelled)
    ));
    assert!(matches!(
        encoder.add_audio(tone(0.1, 1)),
        Err(EngineError::Cancelled)
    ));
    assert!(matches!(encoder.finish(), Err(EngineError::Cancelled)));
}

fn refused<T>(result: Result<T, EngineError>) -> bool {
    matches!(result, Err(EngineError::CannotMakeWebm { .. }))
}

#[test]
fn frames_and_sound_the_encoder_cannot_take_are_refused() {
    let encoder = WebmEncoder::with_speed(
        320,
        180,
        30.0,
        None,
        Quality::Balanced,
        Cancellation::new(),
        FAST,
    )
    .expect("the encoder starts");
    assert!(refused(encoder.add_frame(frame(640, 360, 0), 0.0)));
    assert!(refused(encoder.add_audio(tone(0.1, 1))));
    encoder
        .add_frame(frame(320, 180, 0), 0.5)
        .expect("the frame is taken");
    assert!(refused(encoder.add_frame(frame(320, 180, 1), 0.5)));
    assert!(refused(encoder.add_frame(frame(320, 180, 1), f64::NAN)));

    let stereo = WebmEncoder::with_speed(
        320,
        180,
        30.0,
        Some(2),
        Quality::Balanced,
        Cancellation::new(),
        FAST,
    )
    .expect("the encoder starts");
    assert!(refused(stereo.add_audio(vec![0.0; 3])));
    assert!(matches!(
        WebmEncoder::new(0, 180, 30.0, None, Quality::Balanced, Cancellation::new()),
        Err(EngineError::CannotMakeWebm { .. })
    ));
    assert!(matches!(
        WebmEncoder::new(
            320,
            180,
            30.0,
            Some(3),
            Quality::Balanced,
            Cancellation::new()
        ),
        Err(EngineError::CannotMakeWebm { .. })
    ));
    let empty = WebmEncoder::new(320, 180, 30.0, None, Quality::Balanced, Cancellation::new())
        .expect("the encoder starts");
    assert!(refused(empty.finish()));
}

/// `read_webm`, which the app's tests use since AVFoundation cannot read a WebM, says what the
/// WebM holds.
#[test]
fn read_webm_says_what_the_webm_holds() {
    let webm = encode(320, 180, 30, Some(1));

    let file = read_webm(webm).expect("the WebM reads");
    assert_eq!(file.video_codec, "V_AV1");
    assert_eq!(file.audio_codec.as_deref(), Some("A_OPUS"));
    assert_eq!(file.audio_channels, 1);
    assert_eq!((file.width, file.height), (320, 180));
    assert_eq!(file.video_frames, 30);
    assert!(
        (file.duration - 1.0).abs() <= 1.0 / 30.0,
        "{} s",
        file.duration
    );

    assert!(read_webm(b"not a WebM".to_vec()).is_err());
}
