import Foundation
import ScrunchDecoderProtocol

public enum ClipboardOutcome: Equatable, Sendable {
    /// The clipboard holds a changed image: smaller, or the same size with metadata blanked.
    /// `before` is the size of the original copy and `after` the size at the end of the run:
    /// with two tiers (#28), the final result, never both. `historyEntry` is the id of the
    /// History entry the run records; nil without History or with History Off.
    case replaced(before: Int, after: Int, historyEntry: HistoryEntry.ID? = nil)
    /// The clipboard holds the HDR image with the metadata the policy removes blanked where it
    /// was, the same size, every other byte as it was. `historyEntry` as for `replaced` (#13).
    case hdrMetadataRemoved(size: Int, historyEntry: HistoryEntry.ID? = nil)
    /// The clipboard holds the HDR image with the metadata the policy removes blanked where it
    /// was, the same size, but what made it HDR went with that metadata: it shows as SDR.
    /// `historyEntry` as for `replaced` (#13).
    case hdrFlattened(size: Int, historyEntry: HistoryEntry.ID? = nil)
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

extension ClipboardOutcome {
    /// The History entry the run records; nil when it records none.
    public var historyEntry: HistoryEntry.ID? {
        switch self {
        case let .replaced(_, _, entry), let .hdrMetadataRemoved(_, entry), let .hdrFlattened(_, entry): entry
        default: nil
        }
    }
}

/// Optimizes the PNG or JPEG on a pasteboard in place, keeping its format. Neither the pasteboard work nor the engine runs
/// on the main actor, so a large image or a slow source app never blocks the UI.
public struct ClipboardOptimizer: Sendable {
    private let pasteboard: any Pasteboard
    private let engine: any Engine
    private let pasteContext: PasteContext?
    private let clock: RunClock
    private let original: OriginalKeeper?
    private let metadata: MetadataPolicy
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
    ///   - metadata: what every image this run writes keeps of the original's metadata, the
    ///     promised formats included.
    ///   - history: when set, records each run that shrinks the clipboard or blanks an HDR image's
    ///     metadata (#13): the original and the image the clipboard holds at the end, with the
    ///     preset. Never the source app.
    public init(
        pasteboard: any Pasteboard, engine: any Engine, pasteContext: PasteContext? = nil,
        clock: some Clock<Duration> = ContinuousClock(), original: OriginalKeeper? = nil,
        metadata: MetadataPolicy, history: HistoryStore? = nil
    ) {
        self.pasteboard = pasteboard
        self.engine = engine
        self.pasteContext = pasteContext
        self.clock = RunClock(clock)
        self.original = original
        self.metadata = metadata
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
    /// goes on the clipboard, when one is smaller or has metadata removed. Then the full search for `quality` runs on the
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
        // Shared by both writes' promised formats, so a conversion started for the fast tier
        // serves the final result too (#5). Made for this copy only.
        let conversions = pasteContext.map { _ in CopyConversions(original: input, metadata: metadata, engine: engine) }
        /// `transparent` comes with the engine's result, read from pixels it decoded anyway.
        func promise(_ optimized: Data, transparent: Bool) -> PromisedFormats? {
            guard let pasteContext, let conversions else { return nil }
            return PromisedFormats(
                conversions: conversions, copied: image.type, optimized: optimized, opaque: !transparent,
                quality: quality, context: pasteContext
            )
        }
        /// The run ends with `written` on the clipboard: records it in History, without waiting
        /// for the disk.
        func replaced(by written: Data) -> ClipboardOutcome {
            let entry = history?.recordLater(
                original: input, originalType: image.type, optimized: written, optimizedType: image.type, preset: quality
            )
            return .replaced(before: input.count, after: written.count, historyEntry: entry)
        }
        /// The run ends with the HDR image `blanked` on the clipboard, the same size as the
        /// original: records it in History with what happened to its HDR.
        func hdr(_ blanked: Data, lost: Bool) -> ClipboardOutcome {
            let entry = history?.recordLater(
                original: input, originalType: image.type, optimized: blanked, optimizedType: image.type, preset: quality,
                hdr: lost ? .lost : .kept
            )
            return lost
                ? .hdrFlattened(size: input.count, historyEntry: entry)
                : .hdrMetadataRemoved(size: input.count, historyEntry: entry)
        }

        /// Writes `data` over what the clipboard holds now; returns the new change count, or nil
        /// when the clipboard changed. `transparent` is from the engine's result; HDR results are
        /// JPEGs, so never transparent.
        func write(_ data: Data, transparent: Bool = false, over changeCount: Int) async -> Int? {
            let promise = promise(data, transparent: transparent)
            // Warming starts before the write, so a clipboard manager that reads every type right
            // after it finds more of them ready.
            promise?.prepare()
            let kept = await original?.original(before: changeCount)
            guard let written = await pasteboard.replaceImage(data, type: image.type, promising: promise, ifChangeCountIs: changeCount) else {
                promise?.finish()
                return nil
            }
            if let kept { original?.keep(kept, wroteAt: written) }
            return written
        }

        // Tier 1: what the clipboard holds after it, and the change count to write over. A JPEG
        // has no fast lossless step, but when the policy removes metadata the fast step removes
        // it, so the copy does not keep it if the final search fails or has no time. A failed
        // fast step leaves the final search to try.
        var current = (size: input.count, changeCount: image.changeCount)
        // What the run ends with when tier 1's write is the last; evaluated only then, so History
        // records the run once.
        var firstWrite: (() -> ClipboardOutcome)?
        if image.type == .png || !metadata.keepsEverything {
            switch await outcome(of: { () async throws(EngineFailure) in try await engine.optimizeFast(input, metadata: metadata) }) {
            case .cancelled: return .cancelled
            case .failed, .unchanged: break
            case let .changed(fast, transparent):
                guard let written = await write(fast, transparent: transparent, over: current.changeCount) else {
                    return .clipboardChanged
                }
                current = (fast.count, written)
                firstWrite = { replaced(by: fast) }
            case let .hdrMetadataRemoved(blanked):
                guard let written = await write(blanked, over: current.changeCount) else { return .clipboardChanged }
                current = (blanked.count, written)
                firstWrite = { hdr(blanked, lost: false) }
            case let .hdrFlattened(blanked):
                guard let written = await write(blanked, over: current.changeCount) else { return .clipboardChanged }
                current = (blanked.count, written)
                firstWrite = { hdr(blanked, lost: true) }
            }
        }

        // Tier 2: the full search, on the original, with the time left since the run started.
        // Its result replaces tier 1's only when it is smaller; when tier 1 wrote nothing, any
        // changed image goes on the clipboard, even at the same size (metadata blanked
        // where it is). A new copy cancels the search. The helper takes whole milliseconds, so
        // less than 1 ms left is no time left.
        let left = DecoderHelper.optimizerBudget - (clock.elapsed() - start)
        guard left >= .milliseconds(1) else { return firstWrite?() ?? .unchanged(size: input.count, reason: .outOfTime) }
        let final = await cancellingOnNewCopy(since: current.changeCount) { () async throws(EngineFailure) in
            try await engine.optimize(input, quality: quality, metadata: metadata, budget: left)
        }
        switch final {
        case let .changed(optimized, transparent)? where firstWrite == nil || optimized.count < current.size:
            guard await write(optimized, transparent: transparent, over: current.changeCount) != nil else {
                return firstWrite?() ?? .clipboardChanged
            }
            return replaced(by: optimized)
        case let .hdrMetadataRemoved(blanked)? where firstWrite == nil:
            guard await write(blanked, over: current.changeCount) != nil else { return .clipboardChanged }
            return hdr(blanked, lost: false)
        case let .hdrFlattened(blanked)? where firstWrite == nil:
            guard await write(blanked, over: current.changeCount) != nil else { return .clipboardChanged }
            return hdr(blanked, lost: true)
        default:
            break
        }
        if let firstWrite { return firstWrite() }
        switch final {
        case nil: return .clipboardChanged
        case .cancelled: return .cancelled
        case let .failed(reason): return .failed(reason: reason)
        case let .unchanged(reason): return .unchanged(size: input.count, reason: reason)
        // Written above: with no tier 1 write, every changed image goes on the clipboard.
        case .changed, .hdrMetadataRemoved, .hdrFlattened: return .clipboardChanged
        }
    }

    /// What one engine request gave, with a cancelled calling task taking precedence.
    private enum RequestOutcome {
        case changed(Data, transparent: Bool)
        case hdrMetadataRemoved(Data)
        case hdrFlattened(Data)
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
        case let .success(.changed(data, transparent)): return .changed(data, transparent: transparent)
        case let .success(.hdrMetadataRemoved(data)): return .hdrMetadataRemoved(data)
        case let .success(.hdrFlattened(data)): return .hdrFlattened(data)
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
