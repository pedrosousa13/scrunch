import Foundation

public enum ClipboardOutcome: Equatable, Sendable {
    case replaced(before: Int, after: Int)
    /// The engine left the image as it was, for this reason; the pasteboard is untouched.
    case unchanged(size: Int, reason: UnchangedReason)
    case noImage
    /// Automatic mode left the clipboard alone because of the clipboard policy.
    case skipped(SkipReason)
    /// The run was cancelled (automatic mode was paused); the pasteboard is untouched.
    case cancelled
    /// The clipboard changed while the engine was running; the new contents are kept.
    case clipboardChanged
    /// The engine rejected the image data, or the decoder helper failed; the pasteboard is untouched.
    case failed(reason: String)
    /// macOS denies Scrunch clipboard access (Always Deny); nothing was read.
    case accessDenied
}

/// Optimizes the PNG or JPEG on a pasteboard in place, keeping its format. Neither the pasteboard work nor the engine runs
/// on the main actor, so a large image or a slow source app never blocks the UI.
public struct ClipboardOptimizer: Sendable {
    private let pasteboard: any Pasteboard
    private let engine: any Engine
    private let pasteContext: PasteContext?

    /// - Parameters:
    ///   - engine: in the app, an `XPCEngine`, so clipboard bytes are parsed only in the
    ///     sandboxed decoder helper.
    ///   - pasteContext: when set, every format is promised instead of written, made for
    ///     the app that pastes them (`PromisedFormats`).
    public init(pasteboard: any Pasteboard, engine: any Engine, pasteContext: PasteContext? = nil) {
        self.pasteboard = pasteboard
        self.engine = engine
        self.pasteContext = pasteContext
    }

    /// Automatic mode: optimizes only when `ClipboardPolicy` allows it.
    public func runAutomatic(sourceApp: String?, rules: ClipboardRules, quality: QualityPreset) async -> ClipboardOutcome {
        let (types, checked) = await pasteboard.itemTypes()
        switch ClipboardPolicy.decide(items: types, sourceApp: sourceApp, rules: rules) {
        case let .skip(reason): return .skipped(reason)
        case .optimize: return await run(quality: quality, ifChangeCountIs: checked)
        }
    }

    /// Optimizes the image on the pasteboard. When the calling task is cancelled, nothing is written.
    public func run(quality: QualityPreset) async -> ClipboardOutcome {
        await run(quality: quality, ifChangeCountIs: nil)
    }

    /// - Parameter expected: the change count the policy checked; a newer copy is left alone.
    private func run(quality: QualityPreset, ifChangeCountIs expected: Int?) async -> ClipboardOutcome {
        guard let image = await pasteboard.readImage() else { return .noImage }
        let (input, changeCount) = (image.data, image.changeCount)
        if let expected, changeCount != expected { return .clipboardChanged }

        let result: Result<OptimizeOutcome, EngineFailure>
        do throws(EngineFailure) {
            result = .success(try await engine.optimize(input, quality: quality))
        } catch {
            result = .failure(error)
        }

        if Task.isCancelled { return .cancelled }
        switch result {
        case let .failure(failure):
            return .failed(reason: failure.reason)
        case let .success(.unchanged(reason)):
            return .unchanged(size: input.count, reason: reason)
        case let .success(.smaller(optimized)):
            let promise = await promisedFormats(original: image, optimized: optimized, quality: quality)
            guard await pasteboard.replaceImage(optimized, type: image.type, promising: promise, ifChangeCountIs: changeCount) else {
                return .clipboardChanged
            }
            return .replaced(before: input.count, after: optimized.count)
        }
    }

    /// Every format the image can be pasted as, when there is a paste context. A PNG whose
    /// transparency is unknown is not promised as a JPEG.
    private func promisedFormats(original: ClipboardImage, optimized: Data, quality: QualityPreset) async -> PromisedFormats? {
        guard let pasteContext else { return nil }
        let opaque = original.type == .jpeg ? true : ((try? await engine.isOpaque(original.data)) ?? false)
        return PromisedFormats(
            original: original.data, copied: original.type, optimized: optimized, opaque: opaque,
            quality: quality, engine: engine, context: pasteContext
        )
    }
}
