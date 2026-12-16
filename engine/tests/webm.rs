//! A video converted to WebM (#130): the decoder helper decodes the frames and the sound, and the
//! engine encodes them (`WebmEncoder`): AV1 with rav1e, Opus with libopus, in a WebM it writes
//! into a file as it goes. The frames and the sound here are synthetic. The WebM is read back
//! with the engine's `read_webm`.

use std::fs::File;
use std::os::fd::AsRawFd;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use scrunch_engine::{Cancellation, EngineError, Quality, WebmEncoder, WebmFile, read_webm};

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

/// A new empty file for one test's WebM, deleted when it is dropped.
struct Output {
    path: PathBuf,
    file: File,
}

impl Output {
    fn new() -> Self {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let path = std::env::temp_dir().join(format!(
            "scrunch-webm-test-{}-{}.webm",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        let file = File::options()
            .read(true)
            .write(true)
            .create_new(true)
            .open(&path)
            .expect("the output file is made");
        Self { path, file }
    }

    fn fd(&self) -> i32 {
        self.file.as_raw_fd()
    }

    fn bytes(&self) -> Vec<u8> {
        std::fs::read(&self.path).expect("the output file reads")
    }
}

impl Drop for Output {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

/// An encoder at the fastest speed that writes into `output`.
fn fast_encoder(output: &Output, width: u32, height: u32, channels: Option<u8>) -> WebmEncoder {
    encoder_with(output, width, height, channels, Cancellation::new())
}

fn encoder_with(
    output: &Output,
    width: u32,
    height: u32,
    channels: Option<u8>,
    cancellation: Arc<Cancellation>,
) -> WebmEncoder {
    WebmEncoder::with_speed(
        output.fd(),
        width,
        height,
        30.0,
        channels,
        Quality::Balanced,
        cancellation,
        FAST,
    )
    .expect("the encoder starts")
}

/// Encodes `frames` frames of `width` x `height` at 30 fps and, with `channels`, as long a tone,
/// and gives the WebM's bytes.
fn encode(width: u32, height: u32, frames: usize, channels: Option<u8>) -> Vec<u8> {
    let output = Output::new();
    let encoder = fast_encoder(&output, width, height, channels);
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
    let size = encoder.finish().expect("the WebM is written");
    let webm = output.bytes();
    assert_eq!(size, webm.len() as u64, "finish gives the WebM's size");
    webm
}

fn read(webm: &[u8]) -> WebmFile {
    read_webm(webm.to_vec()).expect("the WebM reads")
}

#[test]
fn five_seconds_of_1080p_with_sound_give_a_webm_of_av1_and_opus_as_long_and_as_large() {
    let webm = encode(1920, 1080, 150, Some(2));

    let read = read(&webm);
    assert_eq!(read.video_codec, "V_AV1");
    assert_eq!(read.audio_codec.as_deref(), Some("A_OPUS"));
    assert_eq!((read.width, read.height), (1920, 1080));
    assert_eq!(read.video_frames, 150);
    assert_eq!(read.audio_channels, 2);
    assert_eq!(read.audio_sample_rate, 48_000.0);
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
    assert_eq!(read.video_codec, "V_AV1");
    assert_eq!(read.audio_codec, None);
    assert_eq!(read.audio_channels, 0);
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
    let output = Output::new();
    let encoder = encoder_with(&output, 320, 180, Some(1), Arc::clone(&cancellation));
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
    let output = Output::new();
    let encoder = fast_encoder(&output, 320, 180, None);
    assert!(refused(encoder.add_frame(frame(640, 360, 0), 0.0)));
    assert!(refused(encoder.add_audio(tone(0.1, 1))));
    encoder
        .add_frame(frame(320, 180, 0), 0.5)
        .expect("the frame is taken");
    assert!(refused(encoder.add_frame(frame(320, 180, 1), 0.5)));
    assert!(refused(encoder.add_frame(frame(320, 180, 1), f64::NAN)));

    let stereo_output = Output::new();
    let stereo = fast_encoder(&stereo_output, 320, 180, Some(2));
    assert!(refused(stereo.add_audio(vec![0.0; 3])));
    stereo
        .add_audio(vec![0.0; 960])
        .expect("the sound is taken");
    stereo
        .add_frame(frame(320, 180, 0), 0.0)
        .expect("the frame is taken");
    // The sound goes in before the frames.
    assert!(refused(stereo.add_audio(vec![0.0; 960])));
    let new = |fd, width, channels| {
        WebmEncoder::new(
            fd,
            width,
            180,
            30.0,
            channels,
            Quality::Balanced,
            Cancellation::new(),
        )
    };
    assert!(refused(new(output.fd(), 0, None)));
    assert!(refused(new(output.fd(), 320, Some(3))));
    assert!(refused(new(-1, 320, None)));
    let empty = new(output.fd(), 320, None).expect("the encoder starts");
    assert!(refused(empty.finish()));
}

/// Each AV1 packet goes into the file once rav1e makes it: the file grows before `finish`, so
/// the encoded video is never all held in memory.
#[test]
fn the_webm_is_written_into_the_file_as_the_frames_go_in() {
    let output = Output::new();
    let encoder = fast_encoder(&output, 320, 180, Some(1));
    encoder.add_audio(tone(4.0, 1)).expect("the sound is taken");
    let mut sizes = Vec::new();
    for index in 0..120 {
        encoder
            .add_frame(frame(320, 180, index), index as f64 / 30.0)
            .expect("the frame is taken");
        if index % 30 == 29 {
            sizes.push(output.file.metadata().expect("the file's size").len());
        }
    }

    assert!(sizes[0] > 0, "nothing written after 30 frames: {sizes:?}");
    assert!(
        sizes.windows(2).all(|pair| pair[0] < pair[1]),
        "the file does not grow: {sizes:?}"
    );
    let size = encoder.finish().expect("the WebM is written");
    let read = read(&output.bytes());
    assert_eq!(size, output.bytes().len() as u64);
    assert_eq!(read.video_frames, 120);
    assert_eq!(read.audio_codec.as_deref(), Some("A_OPUS"));
}

/// `read_webm`, which the app's tests use since AVFoundation cannot read a WebM, says what the
/// WebM holds.
#[test]
fn read_webm_says_what_the_webm_holds() {
    let webm = encode(320, 180, 30, Some(1));

    let file = read(&webm);
    assert_eq!(file.video_codec, "V_AV1");
    assert_eq!(file.audio_codec.as_deref(), Some("A_OPUS"));
    assert_eq!(file.audio_channels, 1);
    assert_eq!(file.audio_sample_rate, 48_000.0);
    assert_eq!((file.width, file.height), (320, 180));
    assert_eq!(file.video_frames, 30);
    assert!(
        (file.duration - 1.0).abs() <= 1.0 / 30.0,
        "{} s",
        file.duration
    );

    assert!(read_webm(b"not a WebM".to_vec()).is_err());
}

/// rav1e's throughput at the app's speed (`WebmEncoder::new`), in megapixels a second, on 2 s
/// of 1080p at 30 fps: the frames above, and noise, new in every frame, the worst case for an
/// encoder. ADR-0002's amendment for the WebM hang guard (#130) records it. Run it in release
/// mode and read the table:
///
///     cargo test --release -p scrunch-engine --test webm rav1e_throughput -- --ignored --nocapture
#[test]
#[ignore = "benchmark; run in release mode with --ignored --nocapture"]
fn rav1e_throughput_at_1080p() {
    const FRAMES: usize = 60;
    let (width, height) = (1920u32, 1080u32);
    let mut seed = 0x9E37_79B9_7F4A_7C15u64;
    let mut noise = || {
        (0..width as usize * height as usize)
            .flat_map(|_| {
                seed ^= seed << 13;
                seed ^= seed >> 7;
                seed ^= seed << 17;
                let [r, g, b, ..] = seed.to_le_bytes();
                [r, g, b, 255]
            })
            .collect::<Vec<u8>>()
    };
    let noise: Vec<Vec<u8>> = (0..FRAMES).map(|_| noise()).collect();
    let moving: Vec<Vec<u8>> = (0..FRAMES).map(|i| frame(width, height, i)).collect();
    for (content, frames) in [("moving square", &moving), ("noise", &noise)] {
        for quality in [Quality::Lossless, Quality::Balanced, Quality::Smallest] {
            let output = Output::new();
            let start = std::time::Instant::now();
            let encoder = WebmEncoder::new(
                output.fd(),
                width,
                height,
                30.0,
                None,
                quality,
                Cancellation::new(),
            )
            .expect("the encoder starts");
            for (index, rgba) in frames.iter().enumerate() {
                encoder
                    .add_frame(rgba.clone(), index as f64 / 30.0)
                    .expect("the frame is taken");
            }
            let size = encoder.finish().expect("the WebM is written");
            let seconds = start.elapsed().as_secs_f64();
            let megapixels = (FRAMES as f64) * f64::from(width * height) / 1e6;
            println!(
                "{content}, {quality:?}: {FRAMES} frames in {seconds:.1} s, {:.1} fps, {:.1} Mpx/s, {} KB",
                FRAMES as f64 / seconds,
                megapixels / seconds,
                size / 1000
            );
        }
    }
}
