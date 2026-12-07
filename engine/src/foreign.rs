//! The lossy quality search for an image the engine neither decodes nor encodes: a HEIC, which
//! the decoder helper reads and writes with ImageIO (#161). The helper hands over the decoded
//! pixels and an encoder; the engine runs its quality search and SSIMULACRA2 metric on them, as
//! for JPEG, so every format meets the same targets.

use std::sync::Arc;

use crate::budget::{Cancellation, Deadline, Step, estimate};
use crate::score::Scorer;
use crate::{EngineError, Quality, UnchangedReason, check_size, quality_search};

/// The encoder of a format the engine does not encode itself, given by the Swift side.
#[uniffi::export(with_foreign)]
pub trait ForeignCodec: Send + Sync {
    /// The image encoded at `quality`, from 0 (smallest) to 100, with the metadata the output
    /// keeps; None when the encoder fails.
    fn encode(&self, quality: u8) -> Option<Vec<u8>>;
    /// An output of [`ForeignCodec::encode`] decoded as the input was: 8-bit RGBA, unpremultiplied,
    /// in the input's size and color space. None when it does not decode.
    fn decode(&self, image: Vec<u8>) -> Option<Vec<u8>>;
}

/// The input of [`search_foreign`]: decoded pixels and their color profile.
#[derive(Debug, Clone, uniffi::Record)]
pub struct ForeignImage {
    pub width: u32,
    pub height: u32,
    /// 8-bit RGBA, unpremultiplied, rows top to bottom with no padding.
    pub rgba: Vec<u8>,
    /// The ICC profile of the pixels' color space; None for sRGB.
    pub icc_profile: Option<Vec<u8>>,
}

/// What [`search_foreign`] found.
#[derive(Debug, Clone, uniffi::Record)]
pub struct ForeignSearch {
    /// The smallest output that meets the quality and is smaller than the size limit; None when
    /// there is none.
    pub bytes: Option<Vec<u8>>,
    /// Its SSIMULACRA2 score against the input.
    pub score: f64,
    /// Why there is no output: set when `bytes` is None.
    pub unchanged_reason: Option<UnchangedReason>,
}

/// The encoder qualities searched. Quality 0 is still a valid encode for ImageIO's HEVC.
const QUALITIES: std::ops::RangeInclusive<u8> = 0..=100;

/// Finds the lowest quality of `codec` whose output meets `quality` and is smaller than
/// `size_limit` bytes, as the JPEG search does: the same bisection, budget and cancellation.
/// With no budget (`time_budget_ms` None) it runs to its end. At [`Quality::Lossless`] it
/// searches nothing: the encoder is lossy. An error when the pixels are not `width` × `height`
/// RGBA, or the image is larger than the engine accepts.
#[uniffi::export]
pub fn search_foreign(
    image: ForeignImage,
    size_limit: u64,
    quality: Quality,
    time_budget_ms: Option<u64>,
    codec: Arc<dyn ForeignCodec>,
    cancellation: Arc<Cancellation>,
) -> Result<ForeignSearch, EngineError> {
    check_size(image.width, image.height)?;
    let pixels = u64::from(image.width) * u64::from(image.height);
    if image.rgba.len() as u64 != pixels * 4 {
        return Err(EngineError::InvalidImage {
            reason: format!(
                "{} bytes of pixels for {}x{} RGBA",
                image.rgba.len(),
                image.width,
                image.height
            ),
        });
    }
    let deadline = Deadline::cancellable(
        time_budget_ms.map(std::time::Duration::from_millis),
        cancellation,
    );
    let Some(target) = quality.min_score() else {
        return Ok(unchanged(UnchangedReason::AlreadyOptimal));
    };
    let size_limit = usize::try_from(size_limit).unwrap_or(usize::MAX);
    let qualities = quality_search::Qualities {
        range: QUALITIES,
        last_resort: None,
        pixels,
        encode: estimate(Step::HeicEncode, pixels),
    };
    let (search, _) = quality_search::search(
        qualities,
        target,
        size_limit,
        &deadline,
        |quality| codec.encode(quality),
        || {
            Scorer::for_rgba(
                &image.rgba,
                image.width,
                image.height,
                image.icc_profile.as_deref(),
                &deadline,
            )
        },
        |scorer, bytes| {
            let decoded = codec.decode(bytes.to_vec())?;
            (decoded.len() == image.rgba.len()).then_some(())?;
            scorer.score_rgba(&decoded, &deadline)
        },
    );
    let best = search
        .candidates
        .into_iter()
        .filter(|c| c.bytes.len() < size_limit)
        .filter(|_| !deadline.cancelled())
        .min_by_key(|c| c.bytes.len());
    Ok(match best {
        Some(best) => ForeignSearch {
            bytes: Some(best.bytes),
            score: best.score,
            unchanged_reason: None,
        },
        None if search.encode_failed => unchanged(UnchangedReason::EncodeFailed),
        None if deadline.cut_short() || deadline.cancelled() => {
            unchanged(UnchangedReason::OutOfTime)
        }
        None => unchanged(UnchangedReason::AlreadyOptimal),
    })
}

fn unchanged(reason: UnchangedReason) -> ForeignSearch {
    ForeignSearch {
        bytes: None,
        score: 100.0,
        unchanged_reason: Some(reason),
    }
}

/// For the fuzz target and the corpus replay: [`search_foreign`] on an image and an encoder made
/// from arbitrary bytes. The size, the pixels, the profile and every encoder output come from
/// `data`, and the decoded outputs may be the wrong length, as a broken encoder's would be.
#[doc(hidden)]
pub fn search_foreign_from_bytes(data: &[u8]) {
    struct Echo(Vec<u8>);
    impl ForeignCodec for Echo {
        fn encode(&self, quality: u8) -> Option<Vec<u8>> {
            let end = usize::from(quality).min(self.0.len());
            (!quality.is_multiple_of(7)).then(|| self.0[..end].to_vec())
        }
        fn decode(&self, image: Vec<u8>) -> Option<Vec<u8>> {
            // The right length for most outputs, so the metric runs; wrong for a few.
            let length = if image.len().is_multiple_of(5) {
                self.0.len() / 2
            } else {
                self.0.len()
            };
            (!image.is_empty()).then(|| image.iter().cycle().take(length).copied().collect())
        }
    }
    let [w, h, flags, rest @ ..] = data else {
        return;
    };
    let (width, height) = (u32::from(w % 16) + 1, u32::from(h % 16) + 1);
    let rgba: Vec<u8> = if rest.is_empty() {
        vec![0; (width * height * 4) as usize]
    } else {
        rest.iter()
            .cycle()
            .take((width * height * 4) as usize)
            .copied()
            .collect()
    };
    // The profile comes from the input too, as ImageIO hands over a file's profile.
    let icc_profile = (flags & 1 == 1).then(|| rest.to_vec());
    let codec = Arc::new(Echo(rgba.clone()));
    let image = ForeignImage {
        width,
        height,
        rgba,
        icc_profile,
    };
    let _ = search_foreign(
        image,
        u64::from(*flags),
        Quality::Smallest,
        Some(1000),
        codec,
        Cancellation::new(),
    );
}
