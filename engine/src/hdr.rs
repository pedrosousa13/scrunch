//! Shrinking an HDR JPEG and keeping it HDR (#171): the metadata the policy removes is blanked
//! where it is, the file is split into its primary (SDR base) image and its gain map, each is
//! re-encoded with its own markers, and the container is rebuilt around them.

use crate::budget::{Deadline, Step, estimate};
use crate::jpeg::{self, decode_jpeg};
use crate::jpeg_encode::{Image, JpegEncoder, encode, transcode};
use crate::metadata::{self, gain_map_jpeg};
use crate::{ContentKind, MetadataPolicy};

/// The quality setting (libjpeg scale) of the gain map's one re-encode, when the preset is lossy.
/// Measured with `gain_map_quality_scores` on gain maps made from the photo fixtures and stored
/// at 95: at 85 the gain map scores 81.8 to 86.8 on SSIMULACRA2, above Balanced's target on
/// every fixture, at 34% to 48% less size; at 80 the 12 MP photo's scores 77.5.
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
/// (the lossless rewrite only when None), the gain map as [`reencode_gain_map`] does, each part
/// kept as it is when that is no smaller. None, for the caller
/// to fall back on blanking in place, when the policy's blanking takes the HDR with it, the file
/// is not exactly a primary and a gain map ([`gain_map_jpeg::split`]), the rebuild fails its
/// check, the output is not smaller than the input, or the search was cancelled.
pub(crate) fn shrink(
    input: &[u8],
    target: Option<f64>,
    policy: MetadataPolicy,
    encoder: JpegEncoder,
    deadline: &Deadline,
) -> Option<Shrunk> {
    let blanked = match metadata::blank_metadata(input, policy) {
        Some(blanked) if blanked.flattened => return None,
        Some(blanked) => blanked.bytes,
        None => input.to_vec(),
    };
    let split = gain_map_jpeg::split(&blanked)?;
    let search =
        jpeg::optimize_with(split.base, &split.base_markers, target, encoder, deadline).ok()?;
    let (base, score) = search
        .candidates
        .into_iter()
        .filter(|c| c.bytes.len() < split.base.len())
        .min_by_key(|c| c.bytes.len())
        .map_or((split.base.to_vec(), 100.0), |c| (c.bytes, c.score));
    let gain_map = reencode_gain_map(
        split.gain_map,
        &split.gain_map_markers,
        target.is_some(),
        split.gain_map_pixels(),
        encoder,
        deadline,
    )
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

/// The smaller of the gain map image rewritten losslessly and, when `lossy`, encoded once at
/// [`GAIN_MAP_QUALITY`], gray when it is; each with `markers`. The rewrite wins on a gain map
/// already stored at a low quality setting, which a re-encode would only lose detail from.
/// Each starts only when `deadline` allows it for a gain map of `pixels`; none once cancelled.
fn reencode_gain_map(
    gain_map: &[u8],
    markers: &[(u8, Vec<u8>)],
    lossy: bool,
    pixels: u64,
    encoder: JpegEncoder,
    deadline: &Deadline,
) -> Option<Vec<u8>> {
    let rewrite = deadline
        .allows_first(estimate(Step::JpegRewrite, pixels))
        .then(|| transcode(gain_map, markers, encoder, deadline).ok())
        .flatten();
    let encoded = (lossy && deadline.allows_first(estimate(Step::JpegEncode, pixels)))
        .then(|| encode_gain_map(gain_map, markers, encoder, deadline))
        .flatten();
    rewrite.into_iter().chain(encoded).min_by_key(Vec::len)
}

/// The gain map image encoded at [`GAIN_MAP_QUALITY`] with `encoder`; None when it is neither
/// gray nor YCbCr nor RGB, or the encode fails.
fn encode_gain_map(
    gain_map: &[u8],
    markers: &[(u8, Vec<u8>)],
    encoder: JpegEncoder,
    deadline: &Deadline,
) -> Option<Vec<u8>> {
    use zune_jpeg::zune_core::colorspace::ColorSpace;
    let decoded = decode_jpeg(gain_map).ok()?;
    let gray = match decoded.input_colorspace {
        ColorSpace::Luma => true,
        ColorSpace::YCbCr | ColorSpace::RGB => false,
        _ => return None,
    };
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
    encode(&image, GAIN_MAP_QUALITY, markers, encoder, deadline).ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::jpeg_encode::{EncoderLibrary, hooks};
    use crate::score::{Layout, Scorer};
    use crate::test_common as common;
    use std::time::Instant;

    /// A gray JPEG of `gain` at `quality` from jpegli, with the encoder hooks' lock held.
    fn gray_jpeg(width: usize, height: usize, gain: &[u8], quality: u8) -> Vec<u8> {
        gray_jpeg_with(JpegEncoder::Jpegli, width, height, gain, quality)
    }

    /// [`gray_jpeg`] from `encoder`.
    fn gray_jpeg_with(
        encoder: JpegEncoder,
        width: usize,
        height: usize,
        gain: &[u8],
        quality: u8,
    ) -> Vec<u8> {
        let image = Image {
            pixels: gain,
            width: width as u32,
            height: height as u32,
            gray: true,
        };
        let _lock = hooks::LOCK.lock().unwrap_or_else(|e| e.into_inner());
        encode(&image, quality, &[], encoder, &Deadline::new(None)).unwrap()
    }

    /// The gain map is neither rewritten nor encoded once the search is cancelled, or when
    /// the budget has no room for it, with either encoder.
    #[test]
    fn the_gain_map_is_not_reencoded_without_budget() {
        let (width, height) = (64, 48);
        let gain: Vec<u8> = (0..width * height).map(|i| (i % 251) as u8).collect();
        let gain_map = gray_jpeg(width, height, &gain, 95);
        let pixels = (width * height) as u64;
        let cancellation = crate::Cancellation::new();
        cancellation.cancel();
        let cancelled = Deadline::cancellable(None, cancellation);
        let out_of_time = Deadline::overrun_by(std::time::Duration::from_secs(10));
        let _lock = hooks::LOCK.lock().unwrap_or_else(|e| e.into_inner());
        hooks::set_failing(false, false);

        for encoder in [JpegEncoder::Jpegli, JpegEncoder::Zenjpeg] {
            let reencode =
                |deadline| reencode_gain_map(&gain_map, &[], true, pixels, encoder, deadline);
            assert!(reencode(&cancelled).is_none(), "{encoder:?}");
            assert!(reencode(&out_of_time).is_none(), "{encoder:?}");
            for counted in [
                EncoderLibrary::Jpegli,
                EncoderLibrary::Mozjpeg,
                EncoderLibrary::Zenjpeg,
            ] {
                assert_eq!(hooks::encodes(counted), 0, "{encoder:?}");
            }
            assert!(reencode(&Deadline::new(None)).is_some(), "{encoder:?}");
            hooks::set_failing(false, false);
        }
    }

    /// Picks [`GAIN_MAP_QUALITY`]: for gain maps made from the photo fixtures as a phone makes
    /// them, stored at 95, the size and SSIMULACRA2 of the one re-encode at each quality
    /// setting, by jpegli and by zenjpeg (#186).
    ///
    ///     cargo test --release -p scrunch-engine --lib gain_map_quality -- --ignored --nocapture
    #[test]
    #[ignore = "benchmark; run in release mode with --ignored --nocapture"]
    fn gain_map_quality_scores() {
        let deadline = Deadline::new(None);
        println!("| Fixture | Gain map | Encoder | Quality | Size | SSIMULACRA2 |");
        println!("|---|---|---|---:|---:|---:|");
        for name in ["photo-12mp.jpg", "photos/sky.jpg", "photos/beach.jpg"] {
            let photo = common::decode_rgb(&common::fixture(name));
            let (width, height, gain) = common::gain_map_pixels(&photo);
            let stored = gray_jpeg(width, height, &gain, 95);
            let reference = decode_jpeg(&stored).unwrap();
            let luma: Vec<u8> = reference.rgb.iter().step_by(3).copied().collect();
            let scorer = Scorer::new(
                &reference.rgb,
                Layout::Rgb,
                reference.width,
                reference.height,
                None,
                &deadline,
            )
            .unwrap();
            let size = format!("{width}×{height}, {:.1} KB", stored.len() as f64 / 1000.0);
            for encoder in [JpegEncoder::Jpegli, JpegEncoder::Zenjpeg] {
                for quality in [50, 60, 70, 75, 80, 85, 90, 95] {
                    let output = gray_jpeg_with(encoder, width, height, &luma, quality);
                    let decoded = decode_jpeg(&output).unwrap();
                    let score = scorer.score(&decoded.rgb, &deadline).unwrap();
                    println!(
                        "| {name} | {size} | {encoder:?} | {quality} | {:.1} KB | {score:.1} |",
                        output.len() as f64 / 1000.0
                    );
                }
            }
        }
    }

    /// ADR-0002 (#171): splitting and rebuilding the 12 MP photo as an Ultra HDR file takes
    /// under 5 ms. In the engine, not `engine/tests/benchmark.rs`: the container is not public.
    ///
    ///     cargo test --release -p scrunch-engine --lib split_and_rebuild -- --ignored --nocapture
    #[test]
    #[ignore = "benchmark; run in release mode with --ignored --nocapture"]
    fn split_and_rebuild_take_under_5_ms_on_12_mp() {
        let photo = common::fixture("photo-12mp.jpg");
        let (width, height, gain) = common::gain_map_pixels(&common::decode_rgb(&photo));
        let input = common::ultra_hdr(&photo, &[], &gray_jpeg(width, height, &gain, 95));
        let mut times: Vec<_> = (0..7)
            .map(|_| {
                let start = Instant::now();
                let split = gain_map_jpeg::split(&input).unwrap();
                let output = gain_map_jpeg::rebuild(split.base, split.gain_map, &split).unwrap();
                assert_eq!(output.len(), input.len());
                start.elapsed()
            })
            .collect();
        times.sort();
        let median = times[3];
        println!("split and rebuild, 12 MP: median {median:?}");
        assert!(
            median < std::time::Duration::from_millis(5),
            "took {median:?}"
        );
    }
}
