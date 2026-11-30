import Foundation
import ScrunchDecoderProtocol

public enum ClipboardOutcome: Equatable, Sendable {
    /// The clipboard holds a smaller image. `before` is the size of the original copy and `after`
    /// the size at the end of the run: with two tiers (#28), the final result, never both.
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
    private let clock: RunClock
    private let original: OriginalKeeper?
    private let history: HistoryStore?

    /// How often the final search checks for a new copy, which cancels it.
    public static let copyCheckInterval: Duration = .milliseconds(100)

    /// - Parameters:
    ///   - engine: in the app, an `XPCEngine`, so clipboard bytes are parsed only in the
    ///     sandboxed decoder helper.
    ///   - pasteContext: when set, every format is promised instead of written, made for
    ///     the app that pastes them (`PromisedFormats`).
    ///   - clock: times the run's budget and the checks for a new copy.
    ///   - original: when set, keeps the original of each image this run shrinks, for Restore Original.
    ///   - history: when set, records each run that shrinks the clipboard: the original and the
    ///     image the clipboard holds at the end, with the preset. Never the source app.
    public init(
        pasteboard: any Pasteboard, engine: any Engine, pasteContext: PasteContext? = nil,
        clock: some Clock<Duration> = ContinuousClock(), original: OriginalKeeper? = nil, history: HistoryStore? = nil
    ) {
        self.pasteboard = pasteboard
        self.engine = engine
        self.pasteContext = pasteContext
        self.clock = RunClock(clock)
        self.original = original
        self.history = history
    }

    /// Automatic mode: optimizes only when `ClipboardPolicy` allows it, with the source app's
    /// preset rule when it has one, or else `quality`.
    public func runAutomatic(sourceApp: String?, rules: ClipboardRules, quality: QualityPreset) async -> ClipboardOutcome {
        let (types, checked) = await pasteboard.itemTypes()
        switch ClipboardPolicy.decide(items: types, sourceApp: sourceApp, rules: rules) {
        case let .skip(reason): return .skipped(reason)
        case .optimize:
            return await run(quality: rules.preset(for: sourceApp, global: quality), ifChangeCountIs: checked)
        }
    }

    /// Optimizes the image on the pasteboard in two tiers (#28). First a fast lossless result
    /// goes on the clipboard, when one is smaller. Then the full search for `quality` runs on the
    /// original with what is left of `DecoderHelper.optimizerBudget` since the run started, and
    /// its result replaces the fast one only when it is smaller. A new copy cancels the search.
    /// The outcome counts the run once, from the original to what the clipboard holds at the
    /// end. When the calling task is cancelled, nothing more is written.
    public func run(quality: QualityPreset) async -> ClipboardOutcome {
        await run(quality: quality, ifChangeCountIs: nil)
    }

    /// - Parameter expected: the change count the policy checked; a newer copy is left alone.
    private func run(quality: QualityPreset, ifChangeCountIs expected: Int?) async -> ClipboardOutcome {
        let start = clock.elapsed()
        guard let image = await pasteboard.readImage() else { return .noImage }
        let input = image.data
        if let expected, image.changeCount != expected { return .clipboardChanged }
        var opaque: Bool?
        func promise(_ optimized: Data) async -> PromisedFormats? {
            guard let pasteContext else { return nil }
            if opaque == nil { opaque = await isOpaque(image) }
            return PromisedFormats(
                original: input, copied: image.type, optimized: optimized, opaque: opaque ?? false,
                quality: quality, engine: engine, context: pasteContext
            )
        }
        /// The run ends with `written` on the clipboard: records it in History, without waiting
        /// for the disk.
        func replaced(by written: Data) -> ClipboardOutcome {
            history?.recordLater(
                original: input, originalType: image.type, optimized: written, optimizedType: image.type, preset: quality
            )
            return .replaced(before: input.count, after: written.count)
        }

        // Tier 1: what the clipboard holds after it, and the change count to write over. A JPEG
        // has no fast step. A failed fast step leaves the final search to try.
        var current = (size: input.count, changeCount: image.changeCount)
        var fastWritten: Data?
        if image.type == .png {
            switch await outcome(of: { () async throws(EngineFailure) in try await engine.optimizeFast(input) }) {
            case .cancelled: return .cancelled
            case .failed, .unchanged: break
            case let .smaller(fast):
                let promise = await promise(fast)
                let kept = await original?.original(before: current.changeCount)
                guard let written = await pasteboard.replaceImage(fast, type: image.type, promising: promise, ifChangeCountIs: current.changeCount) else {
                    return .clipboardChanged
                }
                current = (fast.count, written)
                fastWritten = fast
                if let kept { original?.keep(kept, wroteAt: written) }
            }
        }

        // Tier 2: the full search, on the original, with the time left since the run started. Its
        // result is dropped when it is not smaller than what tier 1 left; a new copy cancels it.
        // The helper takes whole milliseconds, so less than 1 ms left is no time left.
        let left = DecoderHelper.optimizerBudget - (clock.elapsed() - start)
        guard left >= .milliseconds(1) else {
            if let fastWritten { return replaced(by: fastWritten) }
            return .unchanged(size: input.count, reason: .outOfTime)
        }
        let final = await cancellingOnNewCopy(since: current.changeCount) { () async throws(EngineFailure) in
            try await engine.optimize(input, quality: quality, budget: left)
        }
        if case let .smaller(optimized)? = final, optimized.count < current.size {
            let promise = await promise(optimized)
            let kept = await original?.original(before: current.changeCount)
            if let written = await pasteboard.replaceImage(optimized, type: image.type, promising: promise, ifChangeCountIs: current.changeCount) {
                if let kept { original?.keep(kept, wroteAt: written) }
                return replaced(by: optimized)
            }
            if let fastWritten { return replaced(by: fastWritten) }
            return .clipboardChanged
        }
        if let fastWritten { return replaced(by: fastWritten) }
        switch final {
        case nil: return .clipboardChanged
        case .cancelled: return .cancelled
        case let .failed(reason): return .failed(reason: reason)
        case let .unchanged(reason): return .unchanged(size: input.count, reason: reason)
        // The engine never returns an image that is not smaller than the input.
        case .smaller: return .unchanged(size: input.count, reason: .alreadyOptimal)
        }
    }

    /// What one engine request gave, with a cancelled calling task taking precedence.
    private enum RequestOutcome {
        case smaller(Data)
        case unchanged(UnchangedReason)
        case failed(String)
        case cancelled
    }

    private func outcome(of request: () async throws(EngineFailure) -> OptimizeOutcome) async -> RequestOutcome {
        let result: Result<OptimizeOutcome, EngineFailure>
        do throws(EngineFailure) {
            result = .success(try await request())
        } catch {
            result = .failure(error)
        }
        if Task.isCancelled { return .cancelled }
        switch result {
        case let .failure(failure): return .failed(failure.reason)
        case let .success(.unchanged(reason)): return .unchanged(reason)
        case let .success(.smaller(data)): return .smaller(data)
        }
    }

    /// Runs `request` while checking the pasteboard every `copyCheckInterval`. When its change
    /// count moves past `changeCount`, cancels the request and returns nil.
    private func cancellingOnNewCopy(
        since changeCount: Int,
        _ request: @escaping @Sendable () async throws(EngineFailure) -> OptimizeOutcome
    ) async -> RequestOutcome? {
        await withTaskGroup(of: RequestOutcome?.self) { group in
            group.addTask { await outcome(of: request) }
            group.addTask {
                while (try? await clock.sleep(Self.copyCheckInterval)) != nil {
                    if await pasteboard.changeCount != changeCount { return nil }
                }
                return .cancelled
            }
            let first = await group.next() ?? .cancelled
            group.cancelAll()
            return first
        }
    }

    /// Whether every pixel is opaque, so the image can be promised as a JPEG. A PNG whose
    /// transparency is unknown is taken as not opaque.
    private func isOpaque(_ image: ClipboardImage) async -> Bool {
        image.type == .jpeg ? true : ((try? await engine.isOpaque(image.data)) ?? false)
    }
}

/// The parts of a `Clock` a run uses, so any clock can be injected.
private struct RunClock: Sendable {
    /// Time since the clock was injected.
    let elapsed: @Sendable () -> Duration
    let sleep: @Sendable (Duration) async throws -> Void

    init<C: Clock<Duration>>(_ clock: C) {
        let origin = clock.now
        elapsed = { origin.duration(to: clock.now) }
        sleep = { try await clock.sleep(for: $0) }
    }
}
