//! A video converted to an animated GIF (#126), with gifski (AGPL-3.0-or-later, ADR-0003).
//! The engine never reads a video: the decoder helper decodes the frames [`gif_plan`] asks for,
//! at its size and times, and hands each to a [`GifEncoder`]. Audio is dropped.

use std::sync::Arc;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread::JoinHandle;

use gifski::collector::{Collector, ImgVec, RGBA8};
use gifski::progress::ProgressReporter;

use crate::{EngineError, Quality};

/// The most frames a second a GIF gets: a faster video is sampled down to it.
pub const GIF_MAX_FRAME_RATE: f64 = 15.0;
/// The longest side of a GIF, in pixels: a larger video is scaled down to it, never up.
pub const GIF_MAX_SIDE: u32 = 800;

/// gifski's quality (1 to 100) for each preset. Lossless is gifski's highest; a GIF of a video
/// is never pixel-identical, since it has at most 256 colors a frame.
const LOSSLESS_QUALITY: u8 = 100;
const BALANCED_QUALITY: u8 = 90;
const SMALLEST_QUALITY: u8 = 70;

/// gifski's quality for `quality`. A Target score gets the quality of the preset whose score
/// it reaches, as a PDF's image settings do: 100 or more (or NaN) is Lossless, at least
/// [`BALANCED_SCORE`](crate::BALANCED_SCORE) is Balanced, and anything lower is Smallest.
/// gifski's quality is not a SSIMULACRA2 score, so the score is never used as it is.
fn gifski_quality(quality: Quality) -> u8 {
    match quality {
        Quality::Lossless => LOSSLESS_QUALITY,
        Quality::Balanced => BALANCED_QUALITY,
        Quality::Smallest => SMALLEST_QUALITY,
        Quality::Target { score } if score.is_nan() || score >= 100.0 => LOSSLESS_QUALITY,
        Quality::Target { score } if score >= crate::BALANCED_SCORE => BALANCED_QUALITY,
        Quality::Target { .. } => SMALLEST_QUALITY,
    }
}

/// What the decoder helper decodes for a GIF: frames of `width` x `height`, upright, at each
/// of `timestamps`, in seconds from the start.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct GifPlan {
    pub width: u32,
    pub height: u32,
    pub timestamps: Vec<f64>,
}

/// The plan for a video `width` x `height` (as it shows, upright) that plays for `duration`
/// seconds at `frame_rate` frames a second: its frame rate capped at [`GIF_MAX_FRAME_RATE`],
/// its longest side at [`GIF_MAX_SIDE`], never upscaled. A frame rate that is not known (0 or
/// not finite) counts as the cap.
#[uniffi::export]
pub fn gif_plan(
    width: u32,
    height: u32,
    duration: f64,
    frame_rate: f64,
) -> Result<GifPlan, EngineError> {
    if width == 0 || height == 0 || !duration.is_finite() || duration <= 0.0 {
        return Err(gif_error("the video has no size or no duration"));
    }
    let rate = if frame_rate.is_finite() && frame_rate > 0.0 {
        frame_rate.min(GIF_MAX_FRAME_RATE)
    } else {
        GIF_MAX_FRAME_RATE
    };
    let longest = width.max(height);
    let (width, height) = if longest > GIF_MAX_SIDE {
        let scale = |side: u32| {
            ((u64::from(side) * u64::from(GIF_MAX_SIDE) + u64::from(longest) / 2)
                / u64::from(longest))
            .max(1) as u32
        };
        (scale(width), scale(height))
    } else {
        (width, height)
    };
    let count = ((duration * rate).round() as usize).max(1);
    let timestamps = (0..count).map(|index| index as f64 / rate).collect();
    Ok(GifPlan {
        width,
        height,
        timestamps,
    })
}

/// One GIF encode with gifski: frames go in with [`GifEncoder::add_frame`], in time order, and
/// [`GifEncoder::finish`] gives the GIF, which loops forever. gifski writes on a thread of its
/// own while frames come. Dropped before it finishes, the encoder stops that thread and gives
/// nothing.
#[derive(uniffi::Object)]
pub struct GifEncoder {
    state: Mutex<Option<Encode>>,
}

struct Encode {
    collector: Option<Collector>,
    writer: Option<JoinHandle<Result<Vec<u8>, gifski::Error>>>,
    width: u32,
    height: u32,
    frames: usize,
    abort: Arc<AtomicBool>,
}

impl Drop for Encode {
    fn drop(&mut self) {
        // Not finished: the writer stops at its next frame, and its thread ends on its own.
        self.abort.store(true, Ordering::Relaxed);
        self.collector = None;
    }
}

/// Stops gifski's writer once the encoder is dropped.
struct Abort(Arc<AtomicBool>);

impl ProgressReporter for Abort {
    fn increase(&mut self) -> bool {
        !self.0.load(Ordering::Relaxed)
    }
}

#[uniffi::export]
impl GifEncoder {
    /// An encoder for frames of `width` x `height` (a [`gif_plan`]'s), at `quality`'s gifski
    /// quality.
    #[uniffi::constructor]
    pub fn new(width: u32, height: u32, quality: Quality) -> Result<Self, EngineError> {
        if width == 0 || height == 0 || width > u32::from(u16::MAX) || height > u32::from(u16::MAX)
        {
            return Err(gif_error("a GIF is 1 to 65535 pixels on each side"));
        }
        let (collector, writer) = gifski::new(gifski::Settings {
            width: Some(width),
            height: Some(height),
            quality: gifski_quality(quality),
            fast: false,
            repeat: gifski::Repeat::Infinite,
        })
        .map_err(gifski_error)?;
        let abort = Arc::new(AtomicBool::new(false));
        let mut reporter = Abort(Arc::clone(&abort));
        let writer = std::thread::Builder::new()
            .name("gifski writer".into())
            .spawn(move || {
                let mut gif = Vec::new();
                writer.write(&mut gif, &mut reporter).map(|()| gif)
            })
            .map_err(|_| gif_error("gifski's writer could not start"))?;
        Ok(Self {
            state: Mutex::new(Some(Encode {
                collector: Some(collector),
                writer: Some(writer),
                width,
                height,
                frames: 0,
                abort,
            })),
        })
    }

    /// Adds the next frame: `rgba`, 8-bit RGBA rows of the encoder's size, shown from
    /// `timestamp` seconds. Each frame shows until the next one's; the last for as long as the
    /// one before it.
    pub fn add_frame(&self, rgba: Vec<u8>, timestamp: f64) -> Result<(), EngineError> {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let encode = state
            .as_mut()
            .ok_or_else(|| gif_error("the GIF is finished"))?;
        let (w, h) = (encode.width as usize, encode.height as usize);
        if rgba.len() != w * h * 4 {
            return Err(gif_error("the frame is not the GIF's size"));
        }
        if !timestamp.is_finite() || timestamp < 0.0 {
            return Err(gif_error("the frame has no time"));
        }
        let pixels: Vec<RGBA8> = rgba
            .as_chunks::<4>()
            .0
            .iter()
            .map(|&[r, g, b, a]| RGBA8::new(r, g, b, a))
            .collect();
        let collector = encode
            .collector
            .as_ref()
            .ok_or_else(|| gif_error("the GIF is finished"))?;
        collector
            .add_frame_rgba(encode.frames, ImgVec::new(pixels, w, h), timestamp)
            .map_err(gifski_error)?;
        encode.frames += 1;
        Ok(())
    }

    /// Ends the encode and returns the GIF. An error when no frame came.
    pub fn finish(&self) -> Result<Vec<u8>, EngineError> {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let mut encode = state
            .take()
            .ok_or_else(|| gif_error("the GIF is finished"))?;
        // Without its collector, the writer writes what it has and ends.
        encode.collector = None;
        let writer = encode
            .writer
            .take()
            .ok_or_else(|| gif_error("the GIF is finished"))?;
        if encode.frames == 0 {
            return Err(gif_error("a GIF needs a frame"));
        }
        writer
            .join()
            .map_err(|_| gif_error("gifski's writer failed"))?
            .map_err(gifski_error)
    }
}

/// A gifski failure, as the engine reports it.
fn gifski_error(error: gifski::Error) -> EngineError {
    gif_error(format!("gifski failed: {error}"))
}

fn gif_error(reason: impl Into<String>) -> EngineError {
    EngineError::CannotMakeGif {
        reason: reason.into(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Each preset's gifski quality, and a Target score's: that of the preset whose score it
    /// reaches, as a PDF's image settings are chosen.
    #[test]
    fn each_quality_maps_to_its_gifski_quality() {
        let cases = [
            (Quality::Lossless, 100),
            (Quality::Balanced, 90),
            (Quality::Smallest, 70),
            (Quality::Target { score: 100.0 }, 100),
            (Quality::Target { score: f64::NAN }, 100),
            (Quality::Target { score: 95.0 }, 90),
            (Quality::Target { score: 80.0 }, 90),
            (Quality::Target { score: 79.9 }, 70),
            (Quality::Target { score: 10.0 }, 70),
        ];
        for (quality, expected) in cases {
            assert_eq!(gifski_quality(quality), expected, "{quality:?}");
        }
    }

    /// A gifski failure is a GIF error of its own, not an invalid image.
    #[test]
    fn a_gifski_failure_is_a_gif_error() {
        let error = gifski_error(gifski::Error::NoFrames);
        assert!(
            matches!(&error, EngineError::CannotMakeGif { reason } if reason.contains("no usable frames")),
            "{error:?}"
        );
    }

    #[test]
    fn a_gif_with_no_frame_or_no_size_is_a_gif_error() {
        let encoder = GifEncoder::new(8, 8, Quality::Balanced).expect("the encoder starts");
        assert!(matches!(
            encoder.finish(),
            Err(EngineError::CannotMakeGif { .. })
        ));
        assert!(matches!(
            GifEncoder::new(0, 8, Quality::Balanced),
            Err(EngineError::CannotMakeGif { .. })
        ));
    }
}
