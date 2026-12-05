import Foundation
import ScrunchDecoderProtocol
import Synchronization

/// Shrinks the files dropped on the menu bar icon, in place (#103). Each dropped item gets the
/// same decision as a copied file (`CopiedFile`, `ClipboardPolicy.decideCopiedFiles`): each
/// PNG or JPEG shrinks, every other item is skipped. A shrunk file is written over in the same
/// file (same inode), only when it got smaller, after its original is saved in the backup
/// store. Drops run one after another, in the order they came, each file in drop order with its
/// own full search; there is no cap on the number of files.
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
    private let write: @Sendable (Data, URL) throws -> Void
    /// The last drop's run, which each new drop waits for; and every drop queued or running,
    /// by number, for `cancel()`.
    private let queue = Mutex<(last: Task<Void, Never>?, runs: [Int: Task<Result, Never>], next: Int)>((nil, [:], 0))
    /// Held by `cancel()` and around each file's last check for a Cancel and its write, so a
    /// Cancel lands before that check or after the write, never between (#172).
    private let writing = Mutex(())

    /// - Parameters:
    ///   - engine: in the app, an `XPCEngine`, so the dropped bytes are parsed only in the
    ///     sandboxed decoder helper.
    ///   - history: when set, records each file that shrank, with its backup.
    ///   - write: writes the shrunk bytes over the file, in place; `writeInPlace` in the app.
    public init(
        engine: any Engine, backups: BackupStore, history: HistoryStore? = nil,
        write: @escaping @Sendable (Data, URL) throws -> Void = DroppedFileShrinker.writeInPlace
    ) {
        self.engine = engine
        self.backups = backups
        self.history = history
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
    /// #171), an HDR image is not written, as before #171. `pureRustPNG` is "Pure-Rust PNG
    /// compression" (#183), for every engine request of the drop.
    @discardableResult
    public func enqueue(
        _ urls: [URL], quality: QualityPreset, metadata: MetadataPolicy, shrinkHDR: Bool, pureRustPNG: Bool
    ) -> Task<Result, Never> {
        queue.withLock { queue in
            let (previous, number) = (queue.last, queue.next)
            queue.next += 1
            let run = Task {
                await previous?.value
                defer { _ = self.queue.withLock { $0.runs.removeValue(forKey: number) } }
                guard !Task.isCancelled else { return Result(outcome: .cancelled, userFileRuns: []) }
                return await self.run(
                    urls, quality: quality, metadata: metadata, shrinkHDR: shrinkHDR, pureRustPNG: pureRustPNG
                )
            }
            queue.runs[number] = run
            queue.last = Task { _ = await run.value }
            return run
        }
    }

    /// Adds files the user sent, by a drop on the menu bar icon (#103) or Shrink with Scrunch
    /// (#107), at the settings both use: Settings' preset, metadata policy, "Shrink HDR images"
    /// and "Pure-Rust PNG compression", read now. One place, so both sources stay the same.
    @discardableResult
    public func enqueue(_ urls: [URL], settings: Settings) -> Task<Result, Never> {
        enqueue(
            urls, quality: settings.quality, metadata: settings.metadata, shrinkHDR: settings.shrinkHDRImages,
            pureRustPNG: settings.pureRustPNGCompression
        )
    }

    /// The user's Cancel (#172): the file in progress is not written, and no later file of its
    /// drop or of a queued drop is shrunk. Files already written stay written, with their
    /// backups. A file being written when it comes is written whole first; once this returns,
    /// nothing more is written. A drop after this runs as usual.
    public func cancel() {
        writing.withLock { _ in queue.withLock { $0.runs.values }.forEach { $0.cancel() } }
    }

    private func run(
        _ urls: [URL], quality: QualityPreset, metadata: MetadataPolicy, shrinkHDR: Bool, pureRustPNG: Bool
    ) async -> Result {
        let runID = HistoryStore.RunID()
        defer { history?.endRunLater(runID) }
        var runs: [HistoryStore.UserFileRun] = []
        let outcome = await CopiedFile.shrinkEach(urls) { index, data, type in
            let (outcome, run) = await shrink(
                urls[index], data, type, quality: quality, metadata: metadata, shrinkHDR: shrinkHDR,
                pureRustPNG: pureRustPNG, run: runID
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
        _ file: URL, _ input: Data, _ type: ImageType, quality: QualityPreset, metadata: MetadataPolicy,
        shrinkHDR: Bool, pureRustPNG: Bool, run runID: HistoryStore.RunID
    ) async -> (ClipboardOutcome, HistoryStore.UserFileRun?) {
        var best: Data?
        if ShrinkTiers.runsFast(type, metadata: metadata),
            case let .changed(fast, _) = await ShrinkTiers.outcome(of: { () async throws(EngineFailure) in
                try await engine.optimizeFast(input, metadata: metadata, pureRustPNG: pureRustPNG)
            }),
            fast.count < input.count {
            best = fast
        }
        let final = await ShrinkTiers.outcome { () async throws(EngineFailure) in
            try await engine.optimize(
                input, quality: quality, metadata: metadata, budget: nil, shrinkHDR: shrinkHDR, pureRustPNG: pureRustPNG
            )
        }
        var hdr: HistoryEntry.HDR?
        switch final {
        case let .changed(optimized, _) where optimized.count < (best?.count ?? input.count): best = optimized
        case let .hdrShrunk(optimized) where optimized.count < (best?.count ?? input.count):
            best = optimized
            hdr = .kept
        default: break
        }
        // Cancelled: nothing is written, not even a smaller fast result (#172).
        if Task.isCancelled { return (.cancelled, nil) }
        guard let best else {
            switch final {
            case .cancelled: return (.cancelled, nil)
            case let .failed(reason): return (.failed(reason: reason), nil)
            case let .unchanged(reason): return (.unchanged(size: input.count, reason: reason), nil)
            case .hdrMetadataRemoved, .hdrShrunk, .hdrFlattened: return (.unchanged(size: input.count, reason: .hdr), nil)
            case .changed: return (.unchanged(size: input.count, reason: .alreadyOptimal), nil)
            }
        }
        let written = writing.withLock { _ -> Swift.Result<BackupStore.ID, any Error>? in
            guard !Task.isCancelled else { return nil }
            return Swift.Result { try backups.backUp(file) { try write(best, $0) } }
        }
        let backup: BackupStore.ID
        switch written {
        case nil: return (.cancelled, nil)
        case let .success(id)?: backup = id
        case .failure?: return (.failed(reason: "could not write the file"), nil)
        }
        let entry = history?.recordLater(
            original: input, originalType: type, optimized: best, optimizedType: type, preset: quality, hdr: hdr,
            backup: backup, run: runID
        )
        return (
            .replaced(before: input.count, after: best.count, historyEntry: entry, hdr: hdr),
            HistoryStore.UserFileRun(backup: backup, originalType: type)
        )
    }
}
