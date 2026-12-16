//! A video converted to WebM (#130): AV1 video with rav1e, Opus audio with libopus, in a WebM
//! that webm-muxer writes. The engine never reads a video: the decoder helper decodes the frames
//! and the sound and hands them to a [`WebmEncoder`]. [`read_webm`] reads back what a WebM holds,
//! for the app's tests, since AVFoundation cannot read a WebM.

use std::ffi::c_int;
use std::io::Cursor;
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
use webm_muxer::{AudioTrack, FrameOptions, Muxer, Options, VideoCodec, VideoTrack};

use crate::{Cancellation, EngineError, Quality};

/// The sample rate of the sound a [`WebmEncoder`] takes, in Hz: Opus's own.
pub const WEBM_SAMPLE_RATE: u32 = 48_000;
/// rav1e's speed (0, slowest, to 10) for the app: its default, a balance of size and time.
const SPEED: u8 = 6;
/// The samples of one channel in an Opus packet: 20 ms at 48 kHz.
const OPUS_FRAME: usize = 960;
/// The largest Opus packet libopus is asked for, as its documentation recommends.
const MAX_OPUS_PACKET: usize = 4000;

/// rav1e's quantizer (0, best, to 255) for `quality`. A Target score gets the quantizer of the
/// preset whose score it reaches, as a GIF's gifski quality does: 100 or more (or NaN) is
/// Lossless, at least [`BALANCED_SCORE`](crate::BALANCED_SCORE) is Balanced, and anything lower
/// is Smallest. An AV1 video is never lossless: Lossless is the best quality the preset gives.
fn quantizer(quality: Quality) -> usize {
    match quality {
        Quality::Lossless => 60,
        Quality::Balanced => 100,
        Quality::Smallest => 140,
        Quality::Target { score } if score.is_nan() || score >= 100.0 => 60,
        Quality::Target { score } if score >= crate::BALANCED_SCORE => 100,
        Quality::Target { .. } => 140,
    }
}

/// The Opus bit rate for each channel, in bits per second, at `quality`'s rav1e quantizer.
fn opus_bitrate_per_channel(quality: Quality) -> i32 {
    match quantizer(quality) {
        ..=60 => 80_000,
        61..=100 => 64_000,
        _ => 48_000,
    }
}

/// One WebM encode: frames go in with [`WebmEncoder::add_frame`], in time order, and the sound
/// with [`WebmEncoder::add_audio`], in any order with the frames; [`WebmEncoder::finish`] gives
/// the WebM. Encoded frames and sound are held in memory until then: nothing is written before
/// the WebM is whole. Once its [`Cancellation`] is cancelled, each call fails with
/// [`EngineError::Cancelled`], and `finish` stops at the next frame it encodes.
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
    video: Vec<VideoPacket>,
    /// The Sequence Header OBU, from the first packet: the WebM's `CodecPrivate` needs it.
    sequence_header: Option<Vec<u8>>,
    opus: Option<Opus>,
}

struct VideoPacket {
    data: Vec<u8>,
    ns: u64,
    keyframe: bool,
}

#[uniffi::export]
impl WebmEncoder {
    /// An encoder for frames of `width` x `height` at about `frame_rate` frames a second (0 or
    /// not finite for 30), and, with `audio_channels` (1 or 2), sound at [`WEBM_SAMPLE_RATE`], at
    /// `quality`. `cancellation` stops it.
    #[uniffi::constructor]
    pub fn new(
        width: u32,
        height: u32,
        frame_rate: f64,
        audio_channels: Option<u8>,
        quality: Quality,
        cancellation: Arc<Cancellation>,
    ) -> Result<Self, EngineError> {
        Self::with_speed(
            width,
            height,
            frame_rate,
            audio_channels,
            quality,
            cancellation,
            SPEED,
        )
    }

    /// Adds the next frame: `rgba`, 8-bit RGBA rows of the encoder's size with BT.709 colors, as
    /// AVFoundation renders a video's frames, shown from `timestamp` seconds, later than the
    /// frame before it.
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
        let mut frame = encode.av1.new_frame();
        rgba_to_yuv420(&rgba, encode.width, encode.height, &mut frame);
        encode
            .av1
            .send_frame(frame)
            .map_err(|status| webm_error(format!("rav1e refused the frame: {status}")))?;
        encode.timestamps.push(ns);
        encode.drain(&self.cancellation)
    }

    /// Adds sound: 32-bit float samples at [`WEBM_SAMPLE_RATE`], full scale ±1, interleaved when
    /// there are two channels, following the sound added before.
    pub fn add_audio(&self, samples: Vec<f32>) -> Result<(), EngineError> {
        self.check_cancelled()?;
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let opus = state
            .as_mut()
            .ok_or_else(|| webm_error("the WebM is finished"))?
            .opus
            .as_mut()
            .ok_or_else(|| webm_error("the WebM has no audio track"))?;
        if !samples.len().is_multiple_of(opus.channels) {
            return Err(webm_error("the samples are not whole frames"));
        }
        opus.add(&samples)
    }

    /// Ends the encode and returns the WebM. An error when no frame came.
    pub fn finish(&self) -> Result<Vec<u8>, EngineError> {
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
        let audio = encode.opus.take().map(Opus::finish).transpose()?;
        encode.mux(audio)
    }
}

impl WebmEncoder {
    /// [`WebmEncoder::new`] at rav1e's `speed` (0 to 10), for tests, which use the fastest.
    #[doc(hidden)]
    pub fn with_speed(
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
                video: Vec::new(),
                sequence_header: None,
                opus,
            })),
            cancellation,
        })
    }

    fn check_cancelled(&self) -> Result<(), EngineError> {
        if self.cancellation.is_cancelled() {
            Err(EngineError::Cancelled)
        } else {
            Ok(())
        }
    }
}

impl Encode {
    /// Takes every packet rav1e has ready, encoding frames as it goes; stops at the next frame
    /// once `cancellation` is cancelled.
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
                    if self.sequence_header.is_none() {
                        self.sequence_header = obus
                            .iter()
                            .find(|obu| obu_type(obu) == OBU_SEQUENCE_HEADER)
                            .map(|obu| obu.to_vec());
                    }
                    // A WebM's AV1 blocks have no temporal delimiter.
                    let data = obus
                        .into_iter()
                        .filter(|obu| obu_type(obu) != OBU_TEMPORAL_DELIMITER)
                        .flatten()
                        .copied()
                        .collect();
                    self.video.push(VideoPacket {
                        data,
                        ns,
                        keyframe: packet.frame_type == FrameType::KEY,
                    });
                }
                Err(EncoderStatus::Encoded) => {}
                Err(EncoderStatus::NeedMoreData | EncoderStatus::LimitReached) => return Ok(()),
                Err(status) => return Err(webm_error(format!("rav1e failed: {status}"))),
            }
        }
    }

    /// The WebM of the encoded video and, with `audio`, its sound.
    fn mux(self, audio: Option<OpusStream>) -> Result<Vec<u8>, EngineError> {
        let mux_error =
            |error: webm_muxer::Error| webm_error(format!("cannot write the WebM: {error}"));
        let sequence_header = self
            .sequence_header
            .ok_or_else(|| webm_error("rav1e wrote no sequence header"))?;
        let mut av1c = self.av1.container_sequence_header();
        av1c.extend_from_slice(&sequence_header);
        let mut muxer = Muxer::new_seekable(
            Cursor::new(Vec::new()),
            Options::new().with_writing_app("Scrunch"),
        )
        .map_err(mux_error)?;
        let video = muxer
            .add_video_track(
                VideoTrack::new(VideoCodec::Av1, self.width as u32, self.height as u32)
                    .with_codec_private(av1c),
            )
            .map_err(mux_error)?;
        let audio = match audio {
            Some(stream) => {
                let track = muxer
                    .add_audio_track(AudioTrack::opus(stream.channels, stream.pre_skip))
                    .map_err(mux_error)?;
                Some((track, stream))
            }
            None => None,
        };
        // The two tracks in time order, the video first at the same time, as the muxer takes them.
        let last_video = self.video.len().saturating_sub(1);
        let mut packets = audio
            .as_ref()
            .map_or(&[][..], |(_, s)| &s.packets[..])
            .iter();
        let mut next_audio = packets.next();
        for (index, frame) in self.video.iter().enumerate() {
            while let (Some(packet), Some((track, _))) = (next_audio, &audio) {
                if packet.ns >= frame.ns {
                    break;
                }
                packet.write(&mut muxer, *track).map_err(mux_error)?;
                next_audio = packets.next();
            }
            let mut options = FrameOptions::new(frame.keyframe);
            if index == last_video {
                options = options.with_duration(self.frame_ns);
            }
            muxer
                .write_frame_with(video, &frame.data, frame.ns, options)
                .map_err(mux_error)?;
        }
        while let (Some(packet), Some((track, _))) = (next_audio, &audio) {
            packet.write(&mut muxer, *track).map_err(mux_error)?;
            next_audio = packets.next();
        }
        Ok(muxer.finish().map_err(mux_error)?.into_inner())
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

// The libopus encoder is only used under the WebmEncoder's Mutex.
unsafe impl Send for Opus {}

impl Drop for Opus {
    fn drop(&mut self) {
        // SAFETY: encoder came from opus_encoder_create and is destroyed once, here.
        unsafe { opus_encoder_destroy(self.encoder) };
    }
}

/// An Opus track's packets, ready to mux.
struct OpusStream {
    channels: u8,
    pre_skip: u16,
    packets: Vec<OpusPacket>,
}

struct OpusPacket {
    data: Vec<u8>,
    ns: u64,
    /// The samples at its end that are not sound, in nanoseconds: the last packet's.
    discard_ns: Option<i64>,
}

impl OpusPacket {
    fn write(
        &self,
        muxer: &mut Muxer<Cursor<Vec<u8>>>,
        track: webm_muxer::TrackId,
    ) -> Result<(), webm_muxer::Error> {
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
    fn finish(mut self) -> Result<OpusStream, EngineError> {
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
        let packets = std::mem::take(&mut self.packets)
            .into_iter()
            .enumerate()
            .map(|(index, data)| OpusPacket {
                data,
                ns: ((index * OPUS_FRAME) as f64 * ns_per_sample).round() as u64,
                discard_ns: (index + 1 == count && padding > 0)
                    .then(|| (padding as f64 * ns_per_sample).round() as i64),
            })
            .collect();
        Ok(OpusStream {
            channels: self.channels as u8,
            pre_skip: self.pre_skip,
            packets,
        })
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
