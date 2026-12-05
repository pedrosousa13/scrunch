import Foundation
import ScrunchDecoderProtocol
import Synchronization

/// Shrinks the files dropped on the menu bar icon, in place (#103). Each dropped item gets the
/// same decision as a copied file (`CopiedFile`, `ClipboardPolicy.decideCopiedFiles`): each
/// PNG or JPEG shrinks, every other item is skipped. A shrunk file is written over in the same
/// file (same inode), only when it got smaller, after its original is saved in the backup
/// store. Drops run one after another, in the order they came, each file in drop order with its
/// own budget; there is no cap on the number of files.
///
/// A drop has no source app, so no app rule applies, and paused automatic mode does not stop
/// it: a drop is the user's own action.
public final class DroppedFileShrinker: Sendable {
    /// What one drop did: its outcome, shown as a copied file's is, and the user files it wrote
    /// over, in drop order, for the capsule's Undo.
    public struct Result: Equatable, Sendable {
        public let outcome: ClipboardOutcome
        public let userFileRuns: [HistoryStore.UserFileRun]
    }

    private let engine: any Engine
    private let backups: BackupStore
    private let history: HistoryStore?
    private let clock: RunClock
    private let write: @Sendable (Data, URL) throws -> Void
    /// The last drop's run; each drop waits for the one before.
    private let queue = Mutex<Task<Void, Never>?>(nil)

    /// - Parameters:
    ///   - engine: in the app, an `XPCEngine`, so the dropped bytes are parsed only in the
    ///     sandboxed decoder helper.
    ///   - history: when set, records each file that shrank, with its backup.
    ///   - clock: times each file's budget.
    ///   - write: writes the shrunk bytes over the file, in place; `writeInPlace` in the app.
    public init(
        engine: any Engine, backups: BackupStore, history: HistoryStore? = nil, clock: some Clock<Duration> = ContinuousClock(),
        write: @escaping @Sendable (Data, URL) throws -> Void = DroppedFileShrinker.writeInPlace
    ) {
        self.engine = engine
        self.backups = backups
        self.history = history
        self.clock = RunClock(clock)
        self.write = write
    }

    /// Writes `data` over `file` in the same file: truncates it and writes, so the file keeps its
    /// inode, and Restore finds it as Scrunch left it (`BackupStore.backUp`).
    public static func writeInPlace(_ data: Data, into file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: data)
    }

    /// Adds a drop to the end of the queue and returns at once. Its run starts once every earlier
    /// drop's run has ended; it never cancels one. With `shrinkHDR` off ("Shrink HDR images",
    /// #171), an HDR image is not written, as before #171.
    @discardableResult
    public func enqueue(
        _ urls: [URL], quality: QualityPreset, metadata: MetadataPolicy, shrinkHDR: Bool = true
    ) -> Task<Result, Never> {
        queue.withLock { last in
            let previous = last
            let run = Task {
                await previous?.value
                return await self.run(urls, quality: quality, metadata: metadata, shrinkHDR: shrinkHDR)
            }
            last = Task { _ = await run.value }
            return run
        }
    }

    private func run(_ urls: [URL], quality: QualityPreset, metadata: MetadataPolicy, shrinkHDR: Bool) async -> Result {
        let runID = HistoryStore.RunID()
        defer { history?.endRunLater(runID) }
        var runs: [HistoryStore.UserFileRun] = []
        let outcome = await CopiedFile.shrinkEach(urls, clock: clock) { index, data, type, start in
            let (outcome, run) = await shrink(
                urls[index], data, type, start: start, quality: quality, metadata: metadata, shrinkHDR: shrinkHDR, run: runID
            )
            if let run { runs.append(run) }
            return outcome
        }
        return Result(outcome: outcome, userFileRuns: runs)
    }

    /// Shrinks one file in the two tiers a copied file gets (`ShrinkTiers`). The smallest result
    /// smaller than the original is written, once. An HDR image whose only change is blanked
    /// metadata is not written, as over several copied files (#73); one that gets smaller and
    /// stays HDR is (#171).
    private func shrink(
        _ file: URL, _ input: Data, _ type: ImageType, start: Duration, quality: QualityPreset, metadata: MetadataPolicy,
        shrinkHDR: Bool, run runID: HistoryStore.RunID
    ) async -> (ClipboardOutcome, HistoryStore.UserFileRun?) {
        var best: Data?
        if ShrinkTiers.runsFast(type, metadata: metadata),
            case let .changed(fast, _) = await ShrinkTiers.outcome(of: { () async throws(EngineFailure) in
                try await engine.optimizeFast(input, metadata: metadata)
            }),
            fast.count < input.count {
            best = fast
        }
        var final = RequestOutcome.unchanged(.outOfTime)
        if let left = ShrinkTiers.budgetLeft(since: start, clock: clock) {
            final = await ShrinkTiers.outcome { () async throws(EngineFailure) in
                try await engine.optimize(input, quality: quality, metadata: metadata, budget: left, shrinkHDR: shrinkHDR)
            }
        }
        var hdrKept = false
        switch final {
        case let .changed(optimized, _) where optimized.count < (best?.count ?? input.count): best = optimized
        case let .hdrShrunk(optimized) where optimized.count < (best?.count ?? input.count):
            best = optimized
            hdrKept = true
        default: break
        }
        guard let best else {
            switch final {
            case .cancelled: return (.cancelled, nil)
            case let .failed(reason): return (.failed(reason: reason), nil)
            case let .unchanged(reason): return (.unchanged(size: input.count, reason: reason), nil)
            case .hdrMetadataRemoved, .hdrShrunk, .hdrFlattened: return (.unchanged(size: input.count, reason: .hdr), nil)
            case .changed: return (.unchanged(size: input.count, reason: .alreadyOptimal), nil)
            }
        }
        let backup: BackupStore.ID
        do {
            backup = try backups.backUp(file) { try write(best, $0) }
        } catch {
            return (.failed(reason: "could not write the file"), nil)
        }
        let entry = history?.recordLater(
            original: input, originalType: type, optimized: best, optimizedType: type, preset: quality, hdr: hdrKept ? .kept : nil,
            backup: backup, run: runID
        )
        return (
            .replaced(before: input.count, after: best.count, historyEntry: entry, hdrKept: hdrKept),
            HistoryStore.UserFileRun(backup: backup, originalType: type)
        )
    }
}
