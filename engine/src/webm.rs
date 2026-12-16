//! A video converted to WebM (#130): AV1 video with rav1e, Opus audio with libopus, in a WebM
//! that webm-muxer writes. The engine never reads a video: the decoder helper decodes the frames
//! and the sound and hands them to a [`WebmEncoder`], which writes the WebM into a file as it
//! goes. [`read_webm`] reads back what a WebM holds, for the app's tests, since AVFoundation
//! cannot read a WebM.

use std::collections::VecDeque;
use std::ffi::c_int;
use std::fs::File;
use std::io::{Cursor, Seek};
use std::os::fd::{BorrowedFd, RawFd};
use std::sync::{Arc, Mutex};

use matroska_demuxer::{Frame as DemuxedFrame, MatroskaFile, TrackType};
use opusic_sys::{
    OPUS_APPLICATION_AUDIO, OPUS_GET_LOOKAHEAD_REQUEST, OPUS_OK, OPUS_SET_BITRATE_REQUEST,
    OpusEncoder, opus_encode_float, opus_encoder_create, opus_encoder_ctl, opus_encoder_destroy,
};
use rav1e::prelude::{
    ChromaSampling, ColorDescription, ColorPrimaries, Config, Context, EncoderConfig,
    EncoderStatus, FrameType, MatrixCoefficients, PixelRange, Rational, SpeedSettings,
    TransferCharacteristics,
};
use webm_muxer::{AudioTrack, FrameOptions, Muxer, Options, TrackId, VideoCodec, VideoTrack};

use crate::{Cancellation, EngineError, Preset, Quality};

/// The sample rate of the sound a [`WebmEncoder`] takes, in Hz: Opus's own.
const WEBM_SAMPLE_RATE: u32 = 48_000;

/// The sample rate of the sound a [`WebmEncoder`] takes, in Hz, 48 kHz (Opus's own), for the
/// decoder helper, which reads the sound at that rate.
#[uniffi::export]
pub fn webm_sample_rate() -> u32 {
    WEBM_SAMPLE_RATE
}

/// rav1e's speed (0, slowest, to 10) for the app: its default, a balance of size and time.
const SPEED: u8 = 6;
/// The samples of one channel in an Opus packet: 20 ms at 48 kHz.
const OPUS_FRAME: usize = 960;
/// The largest Opus packet libopus is asked for, as its documentation recommends.
const MAX_OPUS_PACKET: usize = 4000;

/// rav1e's quantizer (0, best, to 255) for `quality`: that of the preset it reaches
/// ([`Quality::preset`]), as a GIF's gifski quality is. An AV1 video is never lossless: Lossless
/// is the best quality the preset gives.
fn quantizer(quality: Quality) -> usize {
    match quality.preset() {
        Preset::Lossless => 60,
        Preset::Balanced => 100,
        Preset::Smallest => 140,
    }
}

/// The Opus bit rate for each channel, in bits per second, for the preset `quality` reaches.
fn opus_bitrate_per_channel(quality: Quality) -> i32 {
    match quality.preset() {
        Preset::Lossless => 80_000,
        Preset::Balanced => 64_000,
        Preset::Smallest => 48_000,
    }
}

/// One WebM encode, written into a file as it goes: the sound goes in first with
/// [`WebmEncoder::add_audio`], then the frames with [`WebmEncoder::add_frame`], in time order;
/// [`WebmEncoder::finish`] writes the rest and completes the file. Each AV1 packet is written
/// once rav1e makes it, so the video is never held in memory; the Opus packets, a few tens of
/// kilobytes a second, are held until the video reaches their time, as the WebM's time order
/// needs. Once its [`Cancellation`] is cancelled, each call fails with
/// [`EngineError::Cancelled`], and `finish` stops at the next frame it encodes; the file is then
/// part-written, for the caller to discard.
#[derive(uniffi::Object)]
pub struct WebmEncoder {
    state: Mutex<Option<Encode>>,
    cancellation: Arc<Cancellation>,
}

struct Encode {
    av1: Context<u8>,
    width: usize,
    height: usize,
    /// How long a frame shows, in nanoseconds, from the frame rate: the last frame's duration.
    frame_ns: u64,
    /// Each frame's time, in nanoseconds, by its number.
    timestamps: Vec<u64>,
    /// The file the WebM goes into, until the first AV1 packet starts the muxer.
    output: Option<File>,
    muxer: Option<Mux>,
    /// The last AV1 packet, held back until the next one comes: the last of all gets a duration.
    held: Option<VideoPacket>,
    /// The sound's encoder, until the first frame ends the sound.
    opus: Option<Opus>,
    /// The audio track's channels and pre-skip, with sound.
    audio_track: Option<(u8, u16)>,
    /// The Opus packets not yet written, in time order.
    audio: VecDeque<OpusPacket>,
}

/// The muxer and its tracks.
struct Mux {
    muxer: Muxer<File>,
    /// Where the WebM starts in the file.
    start: u64,
    video: TrackId,
    audio: Option<TrackId>,
}

struct VideoPacket {
    data: Vec<u8>,
    ns: u64,
    keyframe: bool,
}

#[uniffi::export]
impl WebmEncoder {
    /// An encoder that writes into `output`, a file descriptor open for writing and seeking,
    /// from its current offset; the encoder writes through its own copy of the descriptor, so the
    /// caller keeps `output` open only for this call. Frames are `width` x `height` at about
    /// `frame_rate` frames a second (0 or not finite for 30), and, with `audio_channels` (1 or 2),
    /// sound at [`webm_sample_rate`], at `quality`. `cancellation` stops it.
    #[uniffi::constructor]
    pub fn new(
        output: i32,
        width: u32,
        height: u32,
        frame_rate: f64,
        audio_channels: Option<u8>,
        quality: Quality,
        cancellation: Arc<Cancellation>,
    ) -> Result<Self, EngineError> {
        Self::with_speed(
            output,
            width,
            height,
            frame_rate,
            audio_channels,
            quality,
            cancellation,
            SPEED,
        )
    }

    /// [`WebmEncoder::new`] at rav1e's `speed` (0 to 10), for tests, which use the fastest (10).
    /// The app uses `new`. An error for a speed past 10.
    #[doc(hidden)]
    #[uniffi::constructor]
    #[allow(clippy::too_many_arguments)]
    pub fn with_speed(
        output: i32,
        width: u32,
        height: u32,
        frame_rate: f64,
        audio_channels: Option<u8>,
        quality: Quality,
        cancellation: Arc<Cancellation>,
        speed: u8,
    ) -> Result<Self, EngineError> {
        if !(1..=16_384).contains(&width) || !(1..=16_384).contains(&height) {
            return Err(webm_error(
                "a WebM's video is 1 to 16384 pixels on each side",
            ));
        }
        if speed > 10 {
            return Err(webm_error("rav1e's speed is 0 to 10"));
        }
        let output = open(output)?;
        let rate = if frame_rate.is_finite() && frame_rate > 0.0 {
            frame_rate
        } else {
            30.0
        };
        let opus = audio_channels
            .map(|channels| Opus::new(channels, quality))
            .transpose()?;
        let config = EncoderConfig {
            width: width as usize,
            height: height as usize,
            time_base: Rational::new(1, rate.round().max(1.0) as u64),
            bit_depth: 8,
            chroma_sampling: ChromaSampling::Cs420,
            pixel_range: PixelRange::Limited,
            color_description: Some(ColorDescription {
                color_primaries: ColorPrimaries::BT709,
                transfer_characteristics: TransferCharacteristics::BT709,
                matrix_coefficients: MatrixCoefficients::BT709,
            }),
            quantizer: quantizer(quality),
            speed_settings: SpeedSettings::from_preset(speed),
            // Tiles let rav1e encode one frame on several threads.
            tiles: std::thread::available_parallelism().map_or(1, |n| n.get().min(8)),
            ..EncoderConfig::default()
        };
        let av1 = Config::new()
            .with_encoder_config(config)
            .new_context()
            .map_err(|error| webm_error(format!("rav1e cannot encode this video: {error}")))?;
        Ok(Self {
            state: Mutex::new(Some(Encode {
                av1,
                width: width as usize,
                height: height as usize,
                frame_ns: (1e9 / rate).round() as u64,
                timestamps: Vec::new(),
                output: Some(output),
                muxer: None,
                held: None,
                audio_track: opus
                    .as_ref()
                    .map(|opus| (opus.channels as u8, opus.pre_skip)),
                opus,
                audio: VecDeque::new(),
            })),
            cancellation,
        })
    }

    /// Adds the next frame: `rgba`, 8-bit RGBA rows of the encoder's size with BT.709 colors, as
    /// AVFoundation renders a video's frames, shown from `timestamp` seconds, later than the
    /// frame before it. The first frame ends the sound.
    pub fn add_frame(&self, rgba: Vec<u8>, timestamp: f64) -> Result<(), EngineError> {
        self.check_cancelled()?;
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let encode = state
            .as_mut()
            .ok_or_else(|| webm_error("the WebM is finished"))?;
        if rgba.len() != encode.width * encode.height * 4 {
            return Err(webm_error("the frame is not the video's size"));
        }
        if !timestamp.is_finite() || timestamp < 0.0 {
            return Err(webm_error("the frame has no time"));
        }
        let ns = (timestamp * 1e9).round() as u64;
        if encode.timestamps.last().is_some_and(|&last| ns <= last) {
            return Err(webm_error("the frame is not later than the one before it"));
        }
        encode.end_audio()?;
        let mut frame = encode.av1.new_frame();
        rgba_to_yuv420(&rgba, encode.width, encode.height, &mut frame);
        encode
            .av1
            .send_frame(frame)
            .map_err(|status| webm_error(format!("rav1e refused the frame: {status}")))?;
        encode.timestamps.push(ns);
        encode.drain(&self.cancellation)
    }

    /// Adds sound: 32-bit float samples at [`webm_sample_rate`], full scale ±1, interleaved when
    /// there are two channels, following the sound added before. Refused after the first frame.
    pub fn add_audio(&self, samples: Vec<f32>) -> Result<(), EngineError> {
        self.check_cancelled()?;
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let encode = state
            .as_mut()
            .ok_or_else(|| webm_error("the WebM is finished"))?;
        if encode.audio_track.is_none() {
            return Err(webm_error("the WebM has no audio track"));
        }
        let opus = encode
            .opus
            .as_mut()
            .ok_or_else(|| webm_error("the sound goes in before the frames"))?;
        if !samples.len().is_multiple_of(opus.channels) {
            return Err(webm_error("the samples are not whole frames"));
        }
        opus.add(&samples)
    }

    /// Ends the encode, completes the WebM in the file, and returns its size in bytes. An error
    /// when no frame came.
    pub fn finish(&self) -> Result<u64, EngineError> {
        self.check_cancelled()?;
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let mut encode = state
            .take()
            .ok_or_else(|| webm_error("the WebM is finished"))?;
        if encode.timestamps.is_empty() {
            return Err(webm_error("a WebM needs a frame"));
        }
        encode.av1.flush();
        encode.drain(&self.cancellation)?;
        self.check_cancelled()?;
        encode.finish()
    }
}

impl WebmEncoder {
    fn check_cancelled(&self) -> Result<(), EngineError> {
        if self.cancellation.is_cancelled() {
            Err(EngineError::Cancelled)
        } else {
            Ok(())
        }
    }
}

/// A file of its own for the descriptor `fd`.
fn open(fd: RawFd) -> Result<File, EngineError> {
    if fd < 0 {
        return Err(webm_error("no file to write the WebM into"));
    }
    // SAFETY: the caller keeps the descriptor open for the call; this duplicates it.
    let borrowed = unsafe { BorrowedFd::borrow_raw(fd) };
    borrowed
        .try_clone_to_owned()
        .map(File::from)
        .map_err(io_error)
}

fn io_error(error: std::io::Error) -> EngineError {
    webm_error(format!("cannot write the WebM: {error}"))
}

fn mux_error(error: webm_muxer::Error) -> EngineError {
    webm_error(format!("cannot write the WebM: {error}"))
}

impl Encode {
    /// Ends the sound, once: its last packets, and their times, are known from here on.
    fn end_audio(&mut self) -> Result<(), EngineError> {
        if let Some(opus) = self.opus.take() {
            self.audio.extend(opus.finish()?);
        }
        Ok(())
    }

    /// Takes every packet rav1e has ready, encoding frames as it goes, and writes each but the
    /// last; stops at the next frame once `cancellation` is cancelled.
    fn drain(&mut self, cancellation: &Cancellation) -> Result<(), EngineError> {
        loop {
            if cancellation.is_cancelled() {
                return Err(EngineError::Cancelled);
            }
            match self.av1.receive_packet() {
                Ok(packet) => {
                    let ns = *self
                        .timestamps
                        .get(packet.input_frameno as usize)
                        .ok_or_else(|| webm_error("rav1e gave a frame that never came"))?;
                    let obus = obus(&packet.data)?;
                    if self.muxer.is_none() {
                        let sequence_header = obus
                            .iter()
                            .find(|obu| obu_type(obu) == OBU_SEQUENCE_HEADER)
                            .ok_or_else(|| webm_error("rav1e wrote no sequence header"))?
                            .to_vec();
                        self.start_muxer(sequence_header)?;
                    }
                    // A WebM's AV1 blocks have no temporal delimiter.
                    let data = obus
                        .into_iter()
                        .filter(|obu| obu_type(obu) != OBU_TEMPORAL_DELIMITER)
                        .flatten()
                        .copied()
                        .collect();
                    let next = VideoPacket {
                        data,
                        ns,
                        keyframe: packet.frame_type == FrameType::KEY,
                    };
                    if let Some(held) = self.held.replace(next) {
                        self.write_video(held, false)?;
                    }
                }
                Err(EncoderStatus::Encoded) => {}
                Err(EncoderStatus::NeedMoreData | EncoderStatus::LimitReached) => return Ok(()),
                Err(status) => return Err(webm_error(format!("rav1e failed: {status}"))),
            }
        }
    }

    /// Starts the muxer on the output file, with the AV1 track, whose `CodecPrivate` needs the
    /// `sequence_header` OBU, and the Opus track, with sound.
    fn start_muxer(&mut self, sequence_header: Vec<u8>) -> Result<(), EngineError> {
        let mut output = self
            .output
            .take()
            .ok_or_else(|| webm_error("the WebM is started"))?;
        let start = output.stream_position().map_err(io_error)?;
        let mut av1c = self.av1.container_sequence_header();
        av1c.extend_from_slice(&sequence_header);
        let mut muxer = Muxer::new_seekable(output, Options::new().with_writing_app("Scrunch"))
            .map_err(mux_error)?;
        let video = muxer
            .add_video_track(
                VideoTrack::new(VideoCodec::Av1, self.width as u32, self.height as u32)
                    .with_codec_private(av1c),
            )
            .map_err(mux_error)?;
        let audio = self
            .audio_track
            .map(|(channels, pre_skip)| muxer.add_audio_track(AudioTrack::opus(channels, pre_skip)))
            .transpose()
            .map_err(mux_error)?;
        self.muxer = Some(Mux {
            muxer,
            start,
            video,
            audio,
        });
        Ok(())
    }

    /// Writes `packet`, after the sound before its time, as the muxer takes the two tracks: in
    /// time order, the video first at the same time. The `last` packet gets the frame's duration.
    fn write_video(&mut self, packet: VideoPacket, last: bool) -> Result<(), EngineError> {
        let mux = self
            .muxer
            .as_mut()
            .ok_or_else(|| webm_error("the WebM is not started"))?;
        while self.audio.front().is_some_and(|audio| audio.ns < packet.ns) {
            if let (Some(audio), Some(track)) = (self.audio.pop_front(), mux.audio) {
                audio.write(&mut mux.muxer, track).map_err(mux_error)?;
            }
        }
        let mut options = FrameOptions::new(packet.keyframe);
        if last {
            options = options.with_duration(self.frame_ns);
        }
        mux.muxer
            .write_frame_with(mux.video, &packet.data, packet.ns, options)
            .map_err(mux_error)
    }

    /// Writes the last AV1 packet and the rest of the sound, completes the WebM, and returns its
    /// size.
    fn finish(mut self) -> Result<u64, EngineError> {
        let last = self
            .held
            .take()
            .ok_or_else(|| webm_error("rav1e gave no frame"))?;
        self.write_video(last, true)?;
        let mut mux = self
            .muxer
            .take()
            .ok_or_else(|| webm_error("the WebM is not started"))?;
        if let Some(track) = mux.audio {
            for audio in self.audio.drain(..) {
                audio.write(&mut mux.muxer, track).map_err(mux_error)?;
            }
        }
        let mut file = mux.muxer.finish().map_err(mux_error)?;
        // The muxer leaves the file at the WebM's end.
        let end = file.stream_position().map_err(io_error)?;
        Ok(end - mux.start)
    }
}

/// An OBU's type, from its header.
fn obu_type(obu: &[u8]) -> u8 {
    (obu[0] >> 3) & 0x0F
}

const OBU_SEQUENCE_HEADER: u8 = 1;
const OBU_TEMPORAL_DELIMITER: u8 = 2;

/// The OBUs of one AV1 temporal unit, as rav1e writes them: each with its size field.
fn obus(data: &[u8]) -> Result<Vec<&[u8]>, EngineError> {
    let mut found = Vec::new();
    let mut at = 0;
    while at < data.len() {
        let header = data[at];
        let mut field = at + 1 + usize::from(header & 0x04 != 0);
        if header & 0x02 == 0 {
            return Err(webm_error("rav1e wrote an OBU with no size"));
        }
        let mut size = 0usize;
        for shift in (0..56).step_by(7) {
            let byte = *data
                .get(field)
                .ok_or_else(|| webm_error("rav1e wrote an OBU that is cut short"))?;
            field += 1;
            size |= usize::from(byte & 0x7F) << shift;
            if byte & 0x80 == 0 {
                break;
            }
        }
        let end = field
            .checked_add(size)
            .filter(|&end| end <= data.len())
            .ok_or_else(|| webm_error("rav1e wrote an OBU that is cut short"))?;
        found.push(&data[at..end]);
        at = end;
    }
    Ok(found)
}

/// 8-bit RGBA rows, BT.709 encoded, into `frame`'s planes: limited-range BT.709 Y'CbCr 4:2:0,
/// each chroma sample from the mean of its 2 x 2 pixels.
fn rgba_to_yuv420(rgba: &[u8], width: usize, height: usize, frame: &mut rav1e::Frame<u8>) {
    const KR: f32 = 0.2126;
    const KB: f32 = 0.0722;
    const KG: f32 = 1.0 - KR - KB;
    let luma = |r: f32, g: f32, b: f32| KR * r + KG * g + KB * b;
    let pixel = |x: usize, y: usize| {
        let at = (y * width + x) * 4;
        [rgba[at], rgba[at + 1], rgba[at + 2]].map(|c| f32::from(c) / 255.0)
    };
    let to_byte = |value: f32| value.round().clamp(0.0, 255.0) as u8;
    let [y_plane, u_plane, v_plane] = &mut frame.planes;
    let stride = y_plane.cfg.stride;
    let rows = y_plane.data_origin_mut();
    for y in 0..height {
        for x in 0..width {
            let [r, g, b] = pixel(x, y);
            rows[y * stride + x] = to_byte(16.0 + 219.0 * luma(r, g, b));
        }
    }
    let (chroma_width, chroma_height) = (width.div_ceil(2), height.div_ceil(2));
    let u_stride = u_plane.cfg.stride;
    let v_stride = v_plane.cfg.stride;
    let us = u_plane.data_origin_mut();
    let vs = v_plane.data_origin_mut();
    for cy in 0..chroma_height {
        for cx in 0..chroma_width {
            let (mut r, mut g, mut b, mut count) = (0.0, 0.0, 0.0, 0.0);
            for y in cy * 2..(cy * 2 + 2).min(height) {
                for x in cx * 2..(cx * 2 + 2).min(width) {
                    let [pr, pg, pb] = pixel(x, y);
                    (r, g, b, count) = (r + pr, g + pg, b + pb, count + 1.0);
                }
            }
            let (r, g, b) = (r / count, g / count, b / count);
            let l = luma(r, g, b);
            us[cy * u_stride + cx] = to_byte(128.0 + 224.0 * (b - l) / (2.0 * (1.0 - KB)));
            vs[cy * v_stride + cx] = to_byte(128.0 + 224.0 * (r - l) / (2.0 * (1.0 - KR)));
        }
    }
}

/// A libopus encoder and the packets it wrote.
struct Opus {
    encoder: *mut OpusEncoder,
    channels: usize,
    /// The samples not yet in a packet, interleaved.
    pending: Vec<f32>,
    /// The sample frames added, per channel.
    added: u64,
    pre_skip: u16,
    packets: Vec<Vec<u8>>,
}

// SAFETY: the libopus encoder has no tie to the thread that made it, and the Opus that owns it
// is only reached under the WebmEncoder's Mutex, so one thread at a time uses it.
unsafe impl Send for Opus {}

impl Drop for Opus {
    fn drop(&mut self) {
        // SAFETY: encoder came from opus_encoder_create and is destroyed once, here.
        unsafe { opus_encoder_destroy(self.encoder) };
    }
}

struct OpusPacket {
    data: Vec<u8>,
    ns: u64,
    /// The samples at its end that are not sound, in nanoseconds: the last packet's.
    discard_ns: Option<i64>,
}

impl OpusPacket {
    fn write(&self, muxer: &mut Muxer<File>, track: TrackId) -> Result<(), webm_muxer::Error> {
        let mut options = FrameOptions::new(true);
        if let Some(ns) = self.discard_ns {
            options = options.with_discard_padding(ns);
        }
        muxer.write_frame_with(track, &self.data, self.ns, options)
    }
}

impl Opus {
    fn new(channels: u8, quality: Quality) -> Result<Self, EngineError> {
        if !(1..=2).contains(&channels) {
            return Err(webm_error("a WebM's sound has 1 or 2 channels"));
        }
        let mut status: c_int = 0;
        // SAFETY: status is written by libopus; the encoder it returns is checked for null.
        let encoder = unsafe {
            opus_encoder_create(
                WEBM_SAMPLE_RATE as i32,
                c_int::from(channels),
                OPUS_APPLICATION_AUDIO,
                &mut status,
            )
        };
        if encoder.is_null() || status != OPUS_OK {
            return Err(webm_error(format!("libopus could not start ({status})")));
        }
        let mut opus = Self {
            encoder,
            channels: usize::from(channels),
            pending: Vec::new(),
            added: 0,
            pre_skip: 0,
            packets: Vec::new(),
        };
        let bitrate = opus_bitrate_per_channel(quality) * i32::from(channels);
        let mut lookahead: i32 = 0;
        // SAFETY: the encoder is live; each request takes the argument libopus documents.
        let (set, get) = unsafe {
            (
                opus_encoder_ctl(encoder, OPUS_SET_BITRATE_REQUEST, bitrate),
                opus_encoder_ctl(
                    encoder,
                    OPUS_GET_LOOKAHEAD_REQUEST,
                    &mut lookahead as *mut i32,
                ),
            )
        };
        if set != OPUS_OK || get != OPUS_OK {
            return Err(webm_error("libopus refused its settings"));
        }
        opus.pre_skip =
            u16::try_from(lookahead).map_err(|_| webm_error("libopus's lookahead is too long"))?;
        Ok(opus)
    }

    /// Takes `samples` and encodes every whole packet of them.
    fn add(&mut self, samples: &[f32]) -> Result<(), EngineError> {
        self.added += (samples.len() / self.channels) as u64;
        self.pending.extend_from_slice(samples);
        let packet = OPUS_FRAME * self.channels;
        let whole = self.pending.len() / packet * packet;
        for chunk in self.pending[..whole].chunks_exact(packet) {
            let mut out = vec![0u8; MAX_OPUS_PACKET];
            // SAFETY: chunk holds OPUS_FRAME frames, and out MAX_OPUS_PACKET bytes.
            let written = unsafe {
                opus_encode_float(
                    self.encoder,
                    chunk.as_ptr(),
                    OPUS_FRAME as c_int,
                    out.as_mut_ptr(),
                    MAX_OPUS_PACKET as i32,
                )
            };
            let written = usize::try_from(written)
                .map_err(|_| webm_error(format!("libopus failed to encode ({written})")))?;
            out.truncate(written);
            self.packets.push(out);
        }
        self.pending.drain(..whole);
        Ok(())
    }

    /// Encodes the rest, with silence after it to fill the last packet and to cover the
    /// encoder's lookahead, and gives the packets with their times. The last packet's discard
    /// padding is the silence a player plays past the sound's end.
    fn finish(mut self) -> Result<Vec<OpusPacket>, EngineError> {
        let added = self.added;
        // Decoders drop the first pre_skip samples, so the encoder needs as many more.
        let needed = added + u64::from(self.pre_skip);
        let packets = needed.div_ceil(OPUS_FRAME as u64);
        let total = packets * OPUS_FRAME as u64;
        let silence = (total - added) as usize * self.channels;
        self.add(&vec![0.0; silence])?;
        let padding = total - needed;
        let ns_per_sample = 1e9 / f64::from(WEBM_SAMPLE_RATE);
        let count = self.packets.len();
        Ok(std::mem::take(&mut self.packets)
            .into_iter()
            .enumerate()
            .map(|(index, data)| OpusPacket {
                data,
                ns: ((index * OPUS_FRAME) as f64 * ns_per_sample).round() as u64,
                discard_ns: (index + 1 == count && padding > 0)
                    .then(|| (padding as f64 * ns_per_sample).round() as i64),
            })
            .collect())
    }
}

/// What a WebM holds (#130), as [`read_webm`] reads it.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct WebmFile {
    /// The video track's codec ID, such as `V_AV1`.
    pub video_codec: String,
    pub width: u32,
    pub height: u32,
    /// How many frames the video track holds.
    pub video_frames: u32,
    /// How long it plays, in seconds, as its Info says.
    pub duration: f64,
    /// The audio track's codec ID, such as `A_OPUS`; None with no audio track.
    pub audio_codec: Option<String>,
    /// The audio track's channels; 0 with no audio track.
    pub audio_channels: u8,
    /// The audio track's sample rate, in Hz; 0 with no audio track.
    pub audio_sample_rate: f64,
}

/// Reads what the WebM `webm` holds: its first video track, its first audio track, if any, and
/// its duration. For the app's tests and checks of the engine's own WebM, never for input.
#[uniffi::export]
pub fn read_webm(webm: Vec<u8>) -> Result<WebmFile, EngineError> {
    let invalid = |error: matroska_demuxer::DemuxError| webm_error(format!("not a WebM: {error}"));
    let mut file = MatroskaFile::open(Cursor::new(webm)).map_err(invalid)?;
    if file.ebml_header().doc_type() != "webm" {
        return Err(webm_error("not a WebM"));
    }
    let video = file
        .tracks()
        .iter()
        .find(|track| track.track_type() == TrackType::Video)
        .ok_or_else(|| webm_error("the WebM has no video track"))?;
    let settings = video
        .video()
        .ok_or_else(|| webm_error("the video track has no size"))?;
    let (number, video_codec) = (video.track_number().get(), video.codec_id().to_string());
    let side = |value: u64| u32::try_from(value).map_err(|_| webm_error("the video is too large"));
    let (width, height) = (
        side(settings.pixel_width().get())?,
        side(settings.pixel_height().get())?,
    );
    let audio = file
        .tracks()
        .iter()
        .find(|track| track.track_type() == TrackType::Audio);
    let audio_codec = audio.map(|track| track.codec_id().to_string());
    let audio_channels = audio
        .and_then(|track| track.audio())
        .map_or(0, |audio| audio.channels().get().min(255) as u8);
    let audio_sample_rate = audio
        .and_then(|track| track.audio())
        .map_or(0.0, |audio| audio.sampling_frequency());
    let scale = file.info().timestamp_scale().get() as f64;
    let duration = file.info().duration().unwrap_or(0.0) * scale / 1e9;
    let mut video_frames = 0u32;
    let mut frame = DemuxedFrame::default();
    while file.next_frame(&mut frame).map_err(invalid)? {
        if frame.track == number {
            video_frames += 1;
        }
    }
    Ok(WebmFile {
        video_codec,
        width,
        height,
        video_frames,
        duration,
        audio_codec,
        audio_channels,
        audio_sample_rate,
    })
}

fn webm_error(reason: impl Into<String>) -> EngineError {
    EngineError::CannotMakeWebm {
        reason: reason.into(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Each preset's rav1e quantizer, and a Target score's: that of the preset whose score it
    /// reaches, as a GIF's quality is chosen.
    #[test]
    fn each_quality_maps_to_its_quantizer() {
        let cases = [
            (Quality::Lossless, 60),
            (Quality::Balanced, 100),
            (Quality::Smallest, 140),
            (Quality::Target { score: f64::NAN }, 60),
            (Quality::Target { score: 100.0 }, 60),
            (Quality::Target { score: 80.0 }, 100),
            (Quality::Target { score: 79.9 }, 140),
        ];
        for (quality, expected) in cases {
            assert_eq!(quantizer(quality), expected, "{quality:?}");
        }
    }

    /// Each preset's Opus bit rate for a channel.
    #[test]
    fn each_preset_maps_to_its_opus_bitrate() {
        let cases = [
            (Quality::Lossless, 80_000),
            (Quality::Balanced, 64_000),
            (Quality::Smallest, 48_000),
            (Quality::Target { score: 79.9 }, 48_000),
        ];
        for (quality, expected) in cases {
            assert_eq!(opus_bitrate_per_channel(quality), expected, "{quality:?}");
        }
    }

    /// rav1e's speeds are 0 to 10: an encoder at a speed past 10 is refused.
    #[test]
    fn with_speed_refuses_a_speed_past_10() {
        let path =
            std::env::temp_dir().join(format!("scrunch-webm-speed-{}.webm", std::process::id()));
        let file = File::create(&path).expect("the output file is made");
        let start = |speed| {
            use std::os::fd::AsRawFd;
            WebmEncoder::with_speed(
                file.as_raw_fd(),
                16,
                16,
                30.0,
                None,
                Quality::Balanced,
                Cancellation::new(),
                speed,
            )
        };
        let refused = [11, u8::MAX].map(|speed| match start(speed) {
            Err(EngineError::CannotMakeWebm { reason }) => reason.contains("speed"),
            _ => false,
        });
        let started = [0, 10].map(|speed| start(speed).is_ok());
        let _ = std::fs::remove_file(&path);
        assert_eq!(refused, [true, true]);
        assert_eq!(started, [true, true]);
    }

    /// White, black and pure red become their limited-range BT.709 values.
    #[test]
    fn rgba_becomes_limited_range_bt709() {
        let config = EncoderConfig {
            width: 16,
            height: 16,
            ..EncoderConfig::default()
        };
        let ctx: Context<u8> = Config::new()
            .with_encoder_config(config)
            .new_context()
            .expect("a context");
        for (rgb, expected) in [
            ([255, 255, 255], (235, 128, 128)),
            ([0, 0, 0], (16, 128, 128)),
            ([255, 0, 0], (63, 102, 240)),
        ] {
            let rgba: Vec<u8> = (0..256)
                .flat_map(|_| [rgb[0], rgb[1], rgb[2], 255])
                .collect();
            let mut frame = ctx.new_frame();
            rgba_to_yuv420(&rgba, 16, 16, &mut frame);
            let [y, u, v] = &frame.planes;
            let got = (y.data_origin()[0], u.data_origin()[0], v.data_origin()[0]);
            assert_eq!(got, expected, "{rgb:?}");
        }
    }
}
