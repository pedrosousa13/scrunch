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
    /// drop's run has ended; it never cancels one.
    @discardableResult
    public func enqueue(_ urls: [URL], quality: QualityPreset, metadata: MetadataPolicy) -> Task<Result, Never> {
        queue.withLock { last in
            let previous = last
            let run = Task {
                await previous?.value
                return await self.run(urls, quality: quality, metadata: metadata)
            }
            last = Task { _ = await run.value }
            return run
        }
    }

    private func run(_ urls: [URL], quality: QualityPreset, metadata: MetadataPolicy) async -> Result {
        var decisions: [ClipboardDecision]
        switch ClipboardPolicy.decideCopiedFiles(urls.map(CopiedFile.check)) {
        case let .skip(reason): return Result(outcome: .skipped(reason), userFileRuns: [])
        case let .shrink(files): decisions = files
        }
        let runID = HistoryStore.RunID()
        defer { history?.endRunLater(runID) }
        var outcomes: [ClipboardOutcome] = []
        var runs: [HistoryStore.UserFileRun] = []
        for (index, url) in urls.enumerated() where decisions[index] == .optimize {
            switch CopiedFile.read(url) {
            case let .skipped(reason):
                decisions[index] = .skip(reason)
            case let .image(data, type):
                let (outcome, run) = await shrink(url, data, type, quality: quality, metadata: metadata, run: runID)
                outcomes.append(outcome)
                if let run { runs.append(run) }
            }
        }
        if outcomes.isEmpty, case let .skip(reason) = ClipboardPolicy.decideCopiedFiles(decisions) {
            return Result(outcome: .skipped(reason), userFileRuns: [])
        }
        // One dropped file reports as one copied file does: its sizes and Compare.
        if urls.count == 1, let outcome = outcomes.first { return Result(outcome: outcome, userFileRuns: runs) }
        return Result(outcome: ClipboardOptimizer.total(outcomes, of: urls.count), userFileRuns: runs)
    }

    /// Shrinks one file in two tiers, as a copied file is (#28): the fast lossless result, then
    /// the full search with what is left of the budget. The smallest result smaller than the
    /// original is written, once. An HDR image whose only change is blanked metadata is not
    /// written, as over several copied files (#73).
    private func shrink(
        _ file: URL, _ input: Data, _ type: ImageType, quality: QualityPreset, metadata: MetadataPolicy, run runID: HistoryStore.RunID
    ) async -> (ClipboardOutcome, HistoryStore.UserFileRun?) {
        let start = clock.elapsed()
        var best: Data?
        var reason: UnchangedReason = .alreadyOptimal
        var failure: String?
        if type == .png || !metadata.keepsEverything {
            if case let .changed(fast, _)? = try? await engine.optimizeFast(input, metadata: metadata), fast.count < input.count {
                best = fast
            }
        }
        // The helper takes whole milliseconds, so less than 1 ms left is no time left.
        let left = DecoderHelper.optimizerBudget - (clock.elapsed() - start)
        if left >= .milliseconds(1) {
            do throws(EngineFailure) {
                switch try await engine.optimize(input, quality: quality, metadata: metadata, budget: left) {
                case let .changed(optimized, _) where optimized.count < (best?.count ?? input.count): best = optimized
                case .changed: break
                case .hdrMetadataRemoved, .hdrFlattened: reason = .hdr
                case let .unchanged(unchanged): reason = unchanged
                }
            } catch {
                failure = error.reason
            }
        } else {
            reason = .outOfTime
        }
        guard let best else {
            if let failure { return (.failed(reason: failure), nil) }
            return (.unchanged(size: input.count, reason: reason), nil)
        }
        let backup: BackupStore.ID
        do {
            backup = try backups.backUp(file) { try write(best, $0) }
        } catch {
            return (.failed(reason: "could not write the file"), nil)
        }
        let entry = history?.recordLater(
            original: input, originalType: type, optimized: best, optimizedType: type, preset: quality, backup: backup,
            run: runID
        )
        return (.replaced(before: input.count, after: best.count, historyEntry: entry), HistoryStore.UserFileRun(backup: backup, originalType: type))
    }
}
