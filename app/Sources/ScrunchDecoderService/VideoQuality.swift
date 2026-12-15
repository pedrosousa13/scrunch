import AVFoundation
import ScrunchDecoderProtocol

/// The VideoToolbox constant-quality value (`AVVideoQualityKey`, 0 to 1) each lossy preset
/// encodes a video at, per codec (#125). Lossless has none: it copies the samples.
///
/// The values are not tuned by hand. `VideoQualityCalibrationTests` encodes short clips at a
/// range of qualities and keeps, for each preset, the lowest quality whose sampled frames all
/// meet the preset's SSIMULACRA2 target on every clip; docs/benchmarks/2026-12-10-video-quality.md
/// has the run and its table, which `calibrated` must match.
public struct VideoQuality: Equatable, Sendable {
    /// The encoders Scrunch tries, in order: HEVC first, H.264 when HEVC is not smaller.
    public enum Codec: String, CaseIterable, Sendable {
        case hevc
        case h264

        var type: AVVideoCodecType { self == .hevc ? .hevc : .h264 }
    }

    public var hevc: [QualityPreset: Double]
    public var h264: [QualityPreset: Double]

    public init(hevc: [QualityPreset: Double], h264: [QualityPreset: Double]) {
        self.hevc = hevc
        self.h264 = h264
    }

    /// The table the calibration benchmark produced.
    public static let calibrated = VideoQuality(
        hevc: [.balanced: 0.85, .smallest: 0.75],
        h264: [.balanced: 0.80, .smallest: 0.70]
    )

    /// The quality `codec` encodes at for `preset`; nil at Lossless, and for a preset the table
    /// has no value for.
    public func value(for preset: QualityPreset, codec: Codec) -> Double? {
        preset == .lossless ? nil : (codec == .hevc ? hevc : h264)[preset]
    }

    /// The SSIMULACRA2 score every sampled frame must reach at `preset`, for video only: a
    /// separate table from the engine's image targets (`BALANCED_SCORE` and `SMALLEST_SCORE`),
    /// chosen with the calibration benchmark so that a typical 30 Mb/s recording shrinks at
    /// Balanced (docs/benchmarks/2026-12-10-video-quality.md). Nil at Lossless.
    public static func target(for preset: QualityPreset) -> Double? {
        switch preset {
        case .lossless: nil
        case .balanced: 75
        case .smallest: 65
        }
    }
}
