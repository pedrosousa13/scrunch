//! Shrinking an HDR JPEG and keeping it HDR (#171): the metadata the policy removes is blanked
//! where it is, the file is split into its primary (SDR base) image and its gain map, each is
//! re-encoded with its own markers, and the container is rebuilt around them.

use crate::budget::Deadline;
use crate::jpeg::{self, decode_jpeg};
use crate::jpeg_encode::{Image, encode, transcode};
use crate::metadata::{self, gain_map_jpeg};
use crate::{ContentKind, MetadataPolicy};

/// The quality setting (libjpeg scale) of the gain map's one re-encode, when the preset is lossy.
/// A gain map is smooth and only scales the base image's brightness, so it takes a lower
/// setting than the base image's search would pick; measured in `gain_map_quality_scores`.
pub(crate) const GAIN_MAP_QUALITY: u8 = 85;

/// An HDR JPEG made smaller, still HDR.
pub(crate) struct Shrunk {
    pub bytes: Vec<u8>,
    /// SSIMULACRA2 score of the primary image against the input's; 100 when it was rewritten
    /// losslessly or kept.
    pub score: f64,
    pub content: Option<ContentKind>,
}

/// The input re-encoded part by part: the primary through the JPEG quality search at `target`
/// (the lossless rewrite only when None), the gain map once at [`GAIN_MAP_QUALITY`] (rewritten
/// losslessly when None), each part kept as it is when that is no smaller. None, for the caller
/// to fall back on blanking in place, when the policy's blanking takes the HDR with it, the file
/// is not exactly a primary and a gain map ([`gain_map_jpeg::split`]), the rebuild fails its
/// check, the output is not smaller than the input, or the search was cancelled.
pub(crate) fn shrink(
    input: &[u8],
    target: Option<f64>,
    policy: MetadataPolicy,
    deadline: &Deadline,
) -> Option<Shrunk> {
    let blanked = match metadata::blank_metadata(input, policy) {
        Some(blanked) if blanked.flattened => return None,
        Some(blanked) => blanked.bytes,
        None => input.to_vec(),
    };
    let split = gain_map_jpeg::split(&blanked)?;
    let search = jpeg::optimize_with(split.base, &split.base_markers, target, deadline).ok()?;
    let (base, score) = search
        .candidates
        .into_iter()
        .filter(|c| c.bytes.len() < split.base.len())
        .min_by_key(|c| c.bytes.len())
        .map_or((split.base.to_vec(), 100.0), |c| (c.bytes, c.score));
    let gain_map = reencode_gain_map(split.gain_map, &split.gain_map_markers, target.is_some())
        .filter(|g| g.len() < split.gain_map.len())
        .unwrap_or_else(|| split.gain_map.to_vec());
    let bytes = gain_map_jpeg::rebuild(&base, &gain_map, &split)?;
    if bytes.len() >= input.len() || deadline.cancelled() {
        return None;
    }
    Some(Shrunk {
        bytes,
        score,
        content: search.content,
    })
}

/// The gain map image encoded once at [`GAIN_MAP_QUALITY`] with `markers`, gray when it is, or
/// when not `lossy` (or it is neither gray nor YCbCr nor RGB) rewritten losslessly.
fn reencode_gain_map(gain_map: &[u8], markers: &[(u8, Vec<u8>)], lossy: bool) -> Option<Vec<u8>> {
    use zune_jpeg::zune_core::colorspace::ColorSpace;
    let decoded = decode_jpeg(gain_map).ok()?;
    let gray = match decoded.input_colorspace {
        ColorSpace::Luma => true,
        ColorSpace::YCbCr | ColorSpace::RGB => false,
        _ => return transcode(gain_map, markers).ok(),
    };
    if !lossy {
        return transcode(gain_map, markers).ok();
    }
    let luma: Vec<u8>;
    let pixels = if gray {
        luma = decoded.rgb.iter().step_by(3).copied().collect();
        &luma
    } else {
        &decoded.rgb
    };
    let image = Image {
        pixels,
        width: decoded.width,
        height: decoded.height,
        gray,
    };
    encode(&image, GAIN_MAP_QUALITY, markers).ok()
}
