import Foundation

/// Settings > Advanced > Maximum size (#119): the longest side, in pixels, of every image Scrunch
/// shrinks. An image larger than it is resized so its longest side is this, its aspect ratio
/// kept; one at or under it keeps its size. Off (no `MaximumSize`) unless the user chose one.
public enum MaximumSize: Int, CaseIterable, Sendable {
    case pixels1280 = 1280
    case pixels1920 = 1920
    case pixels2560 = 2560
    case pixels3840 = 3840

    /// The longest side an image may have, in pixels.
    public var longestSide: Int { rawValue }

    /// "2560 px".
    public var title: String { "\(rawValue) px" }
}

/// The size Resize Images (#142) gives an image, in place of Maximum size (#119).
public enum ResizeSize: Equatable, Sendable {
    /// Its longest side as it shows, in pixels. An image at or under it keeps its size.
    case longestSide(Int)
    /// A share of its width and height, in percent. At 100 or over, it keeps its size.
    case percent(Int)
}

/// Maximum size (#119), or the size Resize Images asked for (#142), for one image over it. Its
/// final tier resizes it so its longest side is `longestSide`, or to `percent` of its size,
/// optimized at the preset in its format (`Engine.downscale`), in place of the full search. It gets
/// no first tier, whose result would be over the limit. When the engine does not resize it (an
/// HDR, animated, multi-page or CMYK image), the full search runs as with no limit, and the image
/// keeps its size, over the limit.
struct MaximumSizeLimit: Sendable {
    /// Nil for a share of the size only.
    let longestSide: Int?
    /// The share of the width and height, in percent.
    var percent = 100

    /// The limit for `image`: nil with no Maximum size, or when the image shows at or under it.
    /// An image whose size the engine cannot read gets the limit too, so it gets no first tier
    /// that could be over it; the final tier still tries to cap it.
    /// With a `resize` (#142), the limit is that size, whatever Maximum size says.
    static func of(
        _ image: Data, maximumSize: MaximumSize?, resize: ResizeSize? = nil, engine: any Engine
    ) async -> MaximumSizeLimit? {
        let longestSide: Int
        switch resize {
        case let .percent(percent)?: return percent < 100 ? MaximumSizeLimit(longestSide: nil, percent: percent) : nil
        case let .longestSide(side)?: longestSide = side
        case nil:
            guard let maximumSize else { return nil }
            longestSide = maximumSize.longestSide
        }
        if let size = try? await engine.shownSize(of: image), max(size.width, size.height) <= longestSide {
            return nil
        }
        return MaximumSizeLimit(longestSide: longestSide)
    }

    /// The final tier: `image` capped at `quality`, as a changed image with no score; or, when
    /// the engine does not resize it, `fullSearch`. `capped` says which.
    func finalTier(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, pureRustPNG: Bool, ownPNGQuantizer: Bool,
        pureRustJPEG: Bool, engine: any Engine,
        otherwise fullSearch: () async throws(EngineFailure) -> OptimizeOutcome
    ) async -> (outcome: RequestOutcome, capped: Bool) {
        var capped = false
        let outcome = await ShrinkTiers.outcome { () async throws(EngineFailure) in
            guard let resized = try await downscale(
                image, quality: quality, metadata: metadata, pureRustPNG: pureRustPNG, ownPNGQuantizer: ownPNGQuantizer,
                pureRustJPEG: pureRustJPEG, engine: engine
            ) else { return try await fullSearch() }
            capped = true
            return .changed(resized.data, transparent: resized.transparent)
        }
        return (outcome, capped)
    }

    /// `image` capped at the highest quality, for a conversion to another format (#159) at the
    /// preset: a PNG or other lossless format without loss, a JPEG re-encoded at the highest
    /// quality the engine's search uses (lossy). Nil when the engine does not resize it: it is
    /// converted at its size.
    func atHighestQuality(
        _ image: Data, metadata: MetadataPolicy, pureRustPNG: Bool, ownPNGQuantizer: Bool, pureRustJPEG: Bool,
        engine: any Engine
    ) async throws(EngineFailure) -> Data? {
        try await downscale(
            image, quality: .lossless, metadata: metadata, pureRustPNG: pureRustPNG, ownPNGQuantizer: ownPNGQuantizer,
            pureRustJPEG: pureRustJPEG, engine: engine
        )?.data
    }

    /// `image` with its longest side at the limit, optimized at `quality`; nil when the engine
    /// refuses to resize it. Resize Images (#142) runs it alone.
    func downscale(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, pureRustPNG: Bool, ownPNGQuantizer: Bool,
        pureRustJPEG: Bool, engine: any Engine
    ) async throws(EngineFailure) -> DownscaledImage? {
        do throws(EngineFailure) {
            return try await engine.downscale(
                image, cropTo: nil, toPercent: percent, longestSide: longestSide, quality: quality, metadata: metadata,
                pureRustPNG: pureRustPNG, ownPNGQuantizer: ownPNGQuantizer, pureRustJPEG: pureRustJPEG
            )
        } catch {
            guard case .rejected = error else { throw error }
            return nil
        }
    }
}
