import Foundation
import ScrunchCore

// The app always passes the user's "Pure-Rust PNG compression" setting (#183); these let tests
// that are not about it leave it at its default, off. "Own PNG quantizer" (#184) and "Pure-Rust
// JPEG encoder" (#186) are off here too.

extension Engine {
    /// `optimize` with "Pure-Rust PNG compression" off.
    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?, shrinkHDR: Bool
    ) async throws(EngineFailure) -> OptimizeOutcome {
        try await optimize(
            image, quality: quality, metadata: metadata, budget: budget, shrinkHDR: shrinkHDR, pureRustPNG: false,
            ownPNGQuantizer: false, pureRustJPEG: false
        )
    }

    /// `optimizeFast` with "Pure-Rust PNG compression" off.
    func optimizeFast(_ image: Data, metadata: MetadataPolicy) async throws(EngineFailure) -> OptimizeOutcome {
        try await optimizeFast(image, metadata: metadata, pureRustPNG: false)
    }

    /// `convert` with "Pure-Rust PNG compression" and "Pure-Rust WebP encoder" (#185) off.
    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy
    ) async throws(EngineFailure) -> Data {
        try await convert(
            image, to: format, quality: quality, metadata: metadata, pureRustPNG: false, ownPNGQuantizer: false,
            pureRustWebP: false, pureRustJPEG: false
        )
    }
}

extension ClipboardOptimizer {
    /// An optimizer with "Pure-Rust PNG compression" off.
    init(
        pasteboard: any Pasteboard, engine: any Engine, pasteContext: PasteContext? = nil,
        clock: some Clock<Duration> = ContinuousClock(), original: OriginalKeeper? = nil,
        metadata: MetadataPolicy, history: HistoryStore? = nil, copies: ShrunkCopyStore? = nil, shrinkHDR: Bool
    ) {
        self.init(
            pasteboard: pasteboard, engine: engine, pasteContext: pasteContext, clock: clock, original: original,
            metadata: metadata, history: history, copies: copies, shrinkHDR: shrinkHDR, pureRustPNG: false,
            ownPNGQuantizer: false, pureRustJPEG: false
        )
    }
}

extension DroppedFileShrinker {
    /// `enqueue` with "Pure-Rust PNG compression" off, writing in place, the default "Save
    /// shrunk files" (#109).
    @discardableResult
    func enqueue(_ urls: [URL], quality: QualityPreset, metadata: MetadataPolicy, shrinkHDR: Bool) -> Task<Result, Never> {
        enqueue(urls, options: Options(
            quality: quality, metadata: metadata, shrinkHDR: shrinkHDR, pureRustPNG: false, ownPNGQuantizer: false,
            pureRustJPEG: false, destination: .inPlace
        ))
    }
}

extension PromisedFormats {
    /// Promised formats with "Pure-Rust PNG compression" off.
    convenience init(
        original: Data, copied: ImageType, optimized: Data, opaque: Bool,
        quality: QualityPreset, metadata: MetadataPolicy, engine: any Engine, context: PasteContext
    ) {
        self.init(
            original: original, copied: copied, optimized: optimized, opaque: opaque, quality: quality, metadata: metadata,
            pureRustPNG: false, ownPNGQuantizer: false, pureRustJPEG: false, engine: engine, context: context
        )
    }
}
