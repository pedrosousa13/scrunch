import AVFoundation
import CoreGraphics
import ScrunchEngine

/// SSIMULACRA2 scores of a shrunk video's frames against the original's (#125), with the
/// engine's metric, as an image is scored (#152); a video has its own targets
/// (`VideoQuality.target(for:)`).
///
/// The engine exports no plain score: `searchForeign` answers whether an image meets a target.
/// Its "encoder" here returns the shrunk frame whatever the quality, so each answer is whether
/// the shrunk frame meets that target, and bisecting the target finds the score.
public enum VideoFrameScore {
    /// How many frames a job checks: at a quarter, half and three quarters of the video.
    public static let samples = 3

    /// The scores of `samples` frames of `shrunk` against the same frames of `original`, in time
    /// order. Each is within `precision` below the real score, and exact at `target`: a score
    /// reported at or above `target` is one that meets it. Scores below 0 are reported as 0.
    /// Once `cancellation` is cancelled (#133), it throws `CancellationError` at the next sample.
    public static func scores(
        of shrunk: AVAsset, against original: AVAsset, target: Double, count: Int = samples,
        cancellation: Cancellation = Cancellation()
    ) async throws -> [Double] {
        let duration = try await original.load(.duration)
        var scores: [Double] = []
        for index in 1...count {
            if cancellation.isCancelled() { throw CancellationError() }
            let time = CMTimeMultiplyByRatio(duration, multiplier: Int32(index), divisor: Int32(count + 1))
            let reference = try await frame(of: original, at: time)
            let distorted = try await frame(of: shrunk, at: time)
            scores.append(try score(distorted, against: reference, target: target))
        }
        return scores
    }

    /// The bisection's last step: half a point.
    static let precision = 0.5

    /// The SSIMULACRA2 score of `distorted` against `reference`, two RGBA frames of the same
    /// size, to within `precision`; `target` is tried first, so the answer is exact there.
    static func score(_ distorted: ForeignImage, against reference: ForeignImage, target: Double) throws -> Double {
        guard distorted.width == reference.width, distorted.height == reference.height else { return 0 }
        let codec = Fixed(distorted.rgba)
        func meets(_ score: Double) throws -> Bool {
            let search = try searchForeign(
                image: reference, sizeLimit: .max, quality: .target(score: score), timeBudgetMs: nil, codec: codec,
                cancellation: Cancellation()
            )
            return search.bytes != nil
        }
        var (low, high) = (0.0, 100.0)
        if try meets(target) { low = target } else { high = target }
        while high - low > precision {
            let middle = (low + high) / 2
            if try meets(middle) { low = middle } else { high = middle }
        }
        return low
    }

    /// An "encoder" whose output decodes to the same pixels at every quality. It encodes from
    /// quality 50 up only: the engine's search tries 100 or 50 first, so each answer takes one or
    /// two scores, and the next step down fails and ends the search.
    private final class Fixed: ForeignCodec, @unchecked Sendable {
        let pixels: Data

        init(_ pixels: Data) {
            self.pixels = pixels
        }

        func encode(quality: UInt8) -> Data? {
            quality >= 50 ? Data([quality]) : nil
        }

        func decode(image: Data) -> Data? {
            pixels
        }
    }

    /// The frame shown at `time`, as stored (without the track's preferred transform), in 8-bit
    /// sRGB RGBA.
    static func frame(of asset: AVAsset, at time: CMTime) async throws -> ForeignImage {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let (image, _) = try await generator.image(at: time)
        let (width, height) = (image.width, image.height)
        var rgba = Data(count: width * height * 4)
        let drawn = rgba.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(
                data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { throw Video.Failure.unreadable("cannot read a frame") }
        return ForeignImage(width: UInt32(width), height: UInt32(height), rgba: rgba, iccProfile: nil)
    }
}
