import Foundation

/// What Fit under (#136) fits for a drop's one PDF that the run shrank or left as it is, already
/// optimal: its original, where the result goes, and the run's settings.
public struct PDFSource: Equatable, Sendable {
    /// Where a fitted PDF goes.
    enum Destination: Equatable, Sendable {
        /// The run wrote the PDF, with `backup` and History's `historyEntry`: each fit writes over
        /// the written file, and the entry shows it.
        case result(backup: BackupStore.ID, historyEntry: HistoryEntry.ID?)
        /// The run left the PDF as it is: the first fit is written for it as a shrunk PDF is, over
        /// it after a backup of its own or as a new file in the output folder, with a History
        /// entry of its own.
        case original(DroppedFileShrinker.UnchangedFilePlacement)
    }

    /// The original PDF: its backup's copy when the run wrote over the file, or the file itself
    /// when the run wrote a new file in the output folder (#109) or left the file as it is.
    public let original: URL
    public let originalSize: Int
    /// The size of the run's own result: the original's, when the run left it as it is.
    public let resultSize: Int
    public let preset: QualityPreset
    public let metadata: MetadataPolicy
    /// The run shrank a signed PDF anyway (#135): Fit under does too. A signed PDF the run
    /// skipped has no `PDFSource`, so no Fit under.
    public let shrinkSigned: Bool
    let destination: Destination
}

/// The result capsule's Fit under for a run's one PDF (#136): the helper shrinks the original
/// again from the run's preset down, lower image quality first and then lower image resolution
/// (`Engine.fitPDF`), and the first PDF at most the limit takes the last result's place where
/// it went: the user file, written over or in the output folder. For a PDF the run left as it
/// is, the first fit is written as a shrunk PDF is, with a backup of its own. Undo puts the
/// original back, as after the run. It goes into a temporary file first, deleted at the end, so
/// Cancel or a PDF that does not fit leaves the last result as it was.
public actor PDFFitter {
    private let source: PDFSource
    private let backups: BackupStore
    private let engine: any Engine
    private let keepFileAttributes: Bool
    private let history: HistoryStore?
    private var isFitting = false
    /// A fit wrote over the run's own result.
    private var isChanged = false
    /// Where the next fit goes: after a first fit of a PDF the run left as it is, that fit's file.
    private var destination: PDFSource.Destination
    /// The original PDF: after a first fit in place of a PDF the run left as it is, its backup's
    /// copy. Nil when that backup has no copy: the file holds the fitted PDF, so no fit starts
    /// from it.
    private var original: URL?
    /// The user file run Undo puts back: the run's, or the first fit's for a PDF the run left as
    /// it is. Nil until then.
    public private(set) var userFileRun: HistoryStore.UserFileRun?

    public init(
        source: PDFSource, backups: BackupStore, engine: any Engine, keepFileAttributes: Bool, history: HistoryStore? = nil
    ) {
        self.source = source
        self.backups = backups
        self.engine = engine
        self.keepFileAttributes = keepFileAttributes
        self.history = history
        destination = source.destination
        original = source.original
        if case let .result(backup, _) = source.destination {
            userFileRun = HistoryStore.UserFileRun(backup: backup, originalType: .pdf)
        }
    }

    /// Fits the original under `limit` bytes and writes it where the result is, as
    /// `ResultDownscaler.fit(under:)` does for an image: `.alreadyUnder` when the run's result is
    /// at or under `limit` and nothing changed it; `.doesNotFit`, and the last result stays, when
    /// nothing fits or the helper fails; `.notFitted`, and nothing written, while a fit runs, when
    /// Cancel stops it, or when the file changed since the run.
    public func fit(under limit: Int) async -> FitResult {
        guard !isFitting else { return .notFitted }
        if !isChanged, source.resultSize <= limit { return .alreadyUnder(limit: limit) }
        isFitting = true
        defer { isFitting = false }
        let temporary = FileManager.default.temporaryDirectory
            .appending(path: "scrunch-\(UUID().uuidString).pdf", directoryHint: .notDirectory)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let original, let opened = CopiedFile.openRegularFile(original),
              FileManager.default.createFile(atPath: temporary.path(percentEncoded: false), contents: nil),
              let output = try? FileHandle(forUpdating: temporary)
        else { return .doesNotFit(limit: limit) }
        let outcome: PDFFitOutcome
        do throws(EngineFailure) {
            defer {
                try? opened.handle.close()
                try? output.close()
            }
            outcome = try await engine.fitPDF(
                input: opened.handle, output: output, under: limit, quality: source.preset, metadata: source.metadata,
                shrinkSigned: source.shrinkSigned
            )
        } catch {
            return error == .cancelled || Task.isCancelled ? .notFitted : .doesNotFit(limit: limit)
        }
        guard !Task.isCancelled else { return .notFitted }
        let (fitted, size, downscaled): (URL, Int, Bool)
        switch outcome {
        case .doesNotFit: return .doesNotFit(limit: limit)
        // The original is under the limit and nothing is smaller: it is the best there is.
        case .underLimit: (fitted, size, downscaled) = (original, source.originalSize, false)
        case let .fitted(written, wasDownscaled):
            // Never more than the limit, whatever the helper says: the size on disk decides.
            guard Self.size(of: temporary) == written, written <= limit else { return .doesNotFit(limit: limit) }
            (fitted, size, downscaled) = (temporary, written, wasDownscaled)
        }
        switch destination {
        case let .result(backup, entry):
            do {
                guard try backups.rewrite(backup, withContentsOf: fitted, keepFileAttributes: keepFileAttributes) else {
                    return .notFitted
                }
            } catch {
                return .doesNotFit(limit: limit)
            }
            if let entry { await history?.replaceOptimizedSize(of: entry, with: size, type: .pdf) }
        case let .original(placement):
            // The file as it is is the best there is: nothing to write.
            guard fitted != original else { return .alreadyUnder(limit: limit) }
            let placed: DroppedFileShrinker.UnchangedFilePlacement.Placed
            do {
                placed = try placement.placeFirst(
                    fitted, size: size, type: .pdf, originalSize: source.originalSize, preset: source.preset,
                    original: original, backups: backups, history: history, keepFileAttributes: keepFileAttributes
                )
            } catch {
                return .doesNotFit(limit: limit)
            }
            userFileRun = placed.run
            destination = .result(backup: placed.run.backup, historyEntry: placed.historyEntry)
            self.original = placed.original
            // The file holds the fitted PDF, and no copy of its original is left to fit from
            // again: the fit failed.
            guard placed.original != nil else {
                isChanged = true
                return .doesNotFit(limit: limit)
            }
        }
        isChanged = true
        return .fitted(before: source.originalSize, after: size, limit: limit, downscaled: downscaled)
    }

    private static func size(of file: URL) -> Int? {
        (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? nil
    }
}
