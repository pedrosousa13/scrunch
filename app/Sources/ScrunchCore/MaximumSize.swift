import Foundation
import Synchronization

/// Settings > Quality > Maximum size (#119): the longest side, in pixels, of every image Scrunch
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
/// limit, and the image keeps its size.
final class SizeCap: Sendable {
    let longestSide: Int
    private let didCap = Mutex(false)

    private init(longestSide: Int) {
        self.longestSide = longestSide
    }

    /// The cap of `image`: nil with no limit, or when the image shows at or under it. An image
    /// whose size the engine cannot read counts as under it, and shrinks as with no limit.
    static func of(_ image: Data, maximumSize: MaximumSize?, engine: any Engine) async -> SizeCap? {
        guard let maximumSize, let size = try? await engine.shownSize(of: image),
              max(size.width, size.height) > maximumSize.longestSide
        else { return nil }
        return SizeCap(longestSide: maximumSize.longestSide)
    }

    /// Whether the final tier's result is the capped image, once `finalTier` returned.
    var capped: Bool { didCap.withLock { $0 } }

    /// The final tier's request: `image` capped at `quality`, as a changed image with no score;
    /// or, when the engine does not resize it, `fullSearch`.
    func finalTier(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, pureRustPNG: Bool, ownPNGQuantizer: Bool,
        pureRustJPEG: Bool, engine: any Engine,
        otherwise fullSearch: () async throws(EngineFailure) -> OptimizeOutcome
    ) async throws(EngineFailure) -> OptimizeOutcome {
        let capped: DownscaledImage
        do throws(EngineFailure) {
            capped = try await engine.downscale(
                image, cropTo: nil, toPercent: 100, longestSide: longestSide, quality: quality, metadata: metadata,
                pureRustPNG: pureRustPNG, ownPNGQuantizer: ownPNGQuantizer, pureRustJPEG: pureRustJPEG
            )
        } catch {
            guard case .rejected = error else { throw error }
            return try await fullSearch()
        }
        didCap.withLock { $0 = true }
        return .changed(capped.data, transparent: capped.transparent)
    }

    /// `image` capped without loss, for a conversion to another format (#159) at the preset: a
    /// PNG as a lossless PNG, a JPEG at the highest quality the engine's search uses. Nil when the
    /// engine does not resize it: it is converted at its size.
    func lossless(
        _ image: Data, metadata: MetadataPolicy, pureRustPNG: Bool, ownPNGQuantizer: Bool, pureRustJPEG: Bool,
        engine: any Engine
    ) async throws(EngineFailure) -> Data? {
        do throws(EngineFailure) {
            return try await engine.downscale(
                image, cropTo: nil, toPercent: 100, longestSide: longestSide, quality: .lossless, metadata: metadata,
                pureRustPNG: pureRustPNG, ownPNGQuantizer: ownPNGQuantizer, pureRustJPEG: pureRustJPEG
            ).data
        } catch {
            guard case .rejected = error else { throw error }
            return nil
        }
    }
}
