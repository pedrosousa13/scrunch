import Foundation
import ScrunchCore

// The app always passes the user's encoder choices (#198); these let tests that are not about
// them leave each at its default (`EncoderSwitches()`): "Shrink HDR images" (#171) on, every
// other switch off.

extension Engine {
    /// `optimize` with the default encoder switches.
    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?
    ) async throws(EngineFailure) -> OptimizeOutcome {
        try await optimize(image, quality: quality, metadata: metadata, budget: budget, encoders: EncoderSwitches())
    }

    /// `optimizeFast` with the default encoder switches.
    func optimizeFast(_ image: Data, metadata: MetadataPolicy) async throws(EngineFailure) -> OptimizeOutcome {
        try await optimizeFast(image, metadata: metadata, encoders: EncoderSwitches())
    }

    /// `convert` with the default encoder switches.
    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy
    ) async throws(EngineFailure) -> Data {
        try await convert(image, to: format, quality: quality, metadata: metadata, encoders: EncoderSwitches())
    }
}

extension ClipboardOptimizer {
    /// An optimizer with the default encoder switches.
    init(
        pasteboard: any Pasteboard, engine: any Engine, pasteContext: PasteContext? = nil,
        clock: some Clock<Duration> = ContinuousClock(), original: OriginalKeeper? = nil,
        metadata: MetadataPolicy, history: HistoryStore? = nil, copies: ShrunkCopyStore? = nil
    ) {
        self.init(
            pasteboard: pasteboard, engine: engine, pasteContext: pasteContext, clock: clock, original: original,
            metadata: metadata, history: history, copies: copies, encoders: EncoderSwitches()
        )
    }
}

extension DroppedFileShrinker {
    /// `enqueue` writing in place, the default "Save shrunk files" (#109), with the default
    /// encoder switches unless `encoders` says otherwise.
    @discardableResult
    func enqueue(
        _ urls: [URL], quality: QualityPreset, metadata: MetadataPolicy, encoders: EncoderSwitches = EncoderSwitches()
    ) -> Task<Result, Never> {
        enqueue(urls, options: Options(quality: quality, metadata: metadata, encoders: encoders, destination: .inPlace))
    }
}

extension PromisedFormats {
    /// Promised formats with the default encoder switches.
    convenience init(
        original: Data, copied: ImageType, optimized: Data, opaque: Bool,
        quality: QualityPreset, metadata: MetadataPolicy, engine: any Engine, context: PasteContext
    ) {
        self.init(
            original: original, copied: copied, optimized: optimized, opaque: opaque, quality: quality, metadata: metadata,
            encoders: EncoderSwitches(), engine: engine, context: context
        )
    }
}
