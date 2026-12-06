import Foundation
import ScrunchCore

// The app always passes the user's "Own PNG quantizer" setting (#184); these let tests that are
// not about it leave it at its default, off.

extension Engine {
    /// `optimize` with "Own PNG quantizer" off.
    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?, shrinkHDR: Bool, pureRustPNG: Bool
    ) async throws(EngineFailure) -> OptimizeOutcome {
        try await optimize(
            image, quality: quality, metadata: metadata, budget: budget, shrinkHDR: shrinkHDR, pureRustPNG: pureRustPNG,
            ownPNGQuantizer: false
        )
    }

    /// `convert` with "Own PNG quantizer" off.
    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy, pureRustPNG: Bool,
        pureRustWebP: Bool
    ) async throws(EngineFailure) -> Data {
        try await convert(
            image, to: format, quality: quality, metadata: metadata, pureRustPNG: pureRustPNG, ownPNGQuantizer: false,
            pureRustWebP: pureRustWebP
        )
    }
}

extension ClipboardOptimizer {
    /// An optimizer with "Own PNG quantizer" off.
    init(
        pasteboard: any Pasteboard, engine: any Engine, pasteContext: PasteContext? = nil,
        clock: some Clock<Duration> = ContinuousClock(), original: OriginalKeeper? = nil,
        metadata: MetadataPolicy, history: HistoryStore? = nil, copies: ShrunkCopyStore? = nil, shrinkHDR: Bool,
        pureRustPNG: Bool
    ) {
        self.init(
            pasteboard: pasteboard, engine: engine, pasteContext: pasteContext, clock: clock, original: original,
            metadata: metadata, history: history, copies: copies, shrinkHDR: shrinkHDR, pureRustPNG: pureRustPNG,
            ownPNGQuantizer: false
        )
    }
}

extension DroppedFileShrinker.Options {
    /// Options with "Own PNG quantizer" off.
    init(
        quality: QualityPreset, metadata: MetadataPolicy, shrinkHDR: Bool, pureRustPNG: Bool,
        keepFileAttributes: Bool, destination: ShrunkFileDestination
    ) {
        self.init(
            quality: quality, metadata: metadata, shrinkHDR: shrinkHDR, pureRustPNG: pureRustPNG, ownPNGQuantizer: false,
            keepFileAttributes: keepFileAttributes, destination: destination
        )
    }
}

extension PromisedFormats {
    /// Promised formats with "Own PNG quantizer" off.
    convenience init(
        original: Data, copied: ImageType, optimized: Data, opaque: Bool,
        quality: QualityPreset, metadata: MetadataPolicy, pureRustPNG: Bool, engine: any Engine, context: PasteContext
    ) {
        self.init(
            original: original, copied: copied, optimized: optimized, opaque: opaque, quality: quality, metadata: metadata,
            pureRustPNG: pureRustPNG, ownPNGQuantizer: false, engine: engine, context: context
        )
    }
}
