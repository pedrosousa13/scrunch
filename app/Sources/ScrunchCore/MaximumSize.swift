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

/// Maximum size (#119) for one image over the limit. Its final tier resizes it so its longest side
/// is `longestSide`, optimized at the preset in its format (`Engine.downscale`), in place of the
/// full search. It gets no first tier, whose result would be over the limit. When the engine does
/// not resize it (an HDR, animated, multi-page or CMYK image), the full search runs as with no
/// limit, and the image keeps its size, over the limit.
struct MaximumSizeLimit: Sendable {
    let longestSide: Int

    /// The limit for `image`: nil with no Maximum size, or when the image shows at or under it.
    /// An image whose size the engine cannot read gets the limit too, so it gets no first tier
    /// that could be over it; the final tier still tries to cap it.
    static func of(_ image: Data, maximumSize: MaximumSize?, engine: any Engine) async -> MaximumSizeLimit? {
        guard let maximumSize else { return nil }
        if let size = try? await engine.shownSize(of: image), max(size.width, size.height) <= maximumSize.longestSide {
            return nil
        }
        return MaximumSizeLimit(longestSide: maximumSize.longestSide)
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
    /// refuses to resize it.
    private func downscale(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, pureRustPNG: Bool, ownPNGQuantizer: Bool,
        pureRustJPEG: Bool, engine: any Engine
    ) async throws(EngineFailure) -> DownscaledImage? {
        do throws(EngineFailure) {
            return try await engine.downscale(
                image, cropTo: nil, toPercent: 100, longestSide: longestSide, quality: quality, metadata: metadata,
                pureRustPNG: pureRustPNG, ownPNGQuantizer: ownPNGQuantizer, pureRustJPEG: pureRustJPEG
            )
        } catch {
            guard case .rejected = error else { throw error }
            return nil
        }
    }
}
