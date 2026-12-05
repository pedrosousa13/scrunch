import Foundation
import ScrunchCore

// The app always passes the user's "Shrink HDR images" setting (#171); these let tests that
// are not about it leave it at its default, on.

extension Engine {
    /// `optimize` with "Shrink HDR images" on.
    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?
    ) async throws(EngineFailure) -> OptimizeOutcome {
        try await optimize(image, quality: quality, metadata: metadata, budget: budget, shrinkHDR: true)
    }
}

extension ClipboardOptimizer {
    /// An optimizer with "Shrink HDR images" on.
    init(
        pasteboard: any Pasteboard, engine: any Engine, pasteContext: PasteContext? = nil,
        clock: some Clock<Duration> = ContinuousClock(), original: OriginalKeeper? = nil,
        metadata: MetadataPolicy, history: HistoryStore? = nil, copies: ShrunkCopyStore? = nil
    ) {
        self.init(
            pasteboard: pasteboard, engine: engine, pasteContext: pasteContext, clock: clock, original: original,
            metadata: metadata, history: history, copies: copies, shrinkHDR: true
        )
    }
}

extension DroppedFileShrinker {
    /// `enqueue` with "Shrink HDR images" on, writing in place.
    @discardableResult
    func enqueue(_ urls: [URL], quality: QualityPreset, metadata: MetadataPolicy) -> Task<Result, Never> {
        enqueue(urls, quality: quality, metadata: metadata, shrinkHDR: true)
    }

    /// `enqueue` writing in place, the default "Save shrunk files" (#109).
    @discardableResult
    func enqueue(_ urls: [URL], quality: QualityPreset, metadata: MetadataPolicy, shrinkHDR: Bool) -> Task<Result, Never> {
        enqueue(urls, options: Options(quality: quality, metadata: metadata, shrinkHDR: shrinkHDR, destination: .inPlace))
    }
}
