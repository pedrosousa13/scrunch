import Foundation

/// What Fit under (#136) fits for a drop's one PDF that the run shrank: its original, where the
/// result went, and the run's settings.
public struct PDFSource: Equatable, Sendable {
    /// The original PDF: its backup's copy when the run wrote over the file, or the file itself
    /// when the run wrote a new file in the output folder (#109).
    public let original: URL
    public let originalSize: Int
    /// The size of the run's own result.
    public let resultSize: Int
    public let preset: QualityPreset
    public let metadata: MetadataPolicy
    /// The run shrank a signed PDF anyway (#135): Fit under does too. A signed PDF the run left
    /// as it is has no `PDFSource`, so no Fit under.
    public let shrinkSigned: Bool
    /// The backup of the file the run wrote, which each fit writes over.
    let backup: BackupStore.ID
    /// History's entry of the run's result, which each fit updates.
    let historyEntry: HistoryEntry.ID?
}

/// The result capsule's Fit under for a run's one PDF (#136): the helper shrinks the original
/// again from the run's preset down, lower image quality first and then lower image resolution
/// (`Engine.fitPDF`), and the first PDF at most the limit takes the last result's place where
/// it went: the user file, written over or in the output folder. Undo puts the original back,
/// as after the run. It goes into a temporary file first, deleted at the end, so Cancel or a
/// PDF that does not fit leaves the last result as it was.
public actor PDFFitter {
    private let source: PDFSource
    private let backups: BackupStore
    private let engine: any Engine
    private let keepFileAttributes: Bool
    private let history: HistoryStore?
    private var isFitting = false
    /// A fit wrote over the run's own result.
    private var isChanged = false

    public init(
        source: PDFSource, backups: BackupStore, engine: any Engine, keepFileAttributes: Bool, history: HistoryStore? = nil
    ) {
        self.source = source
        self.backups = backups
        self.engine = engine
        self.keepFileAttributes = keepFileAttributes
        self.history = history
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
        guard let opened = CopiedFile.openRegularFile(source.original),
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
        case .underLimit: (fitted, size, downscaled) = (source.original, source.originalSize, false)
        case let .fitted(written, wasDownscaled):
            // Never more than the limit, whatever the helper says: the size on disk decides.
            guard Self.size(of: temporary) == written, written <= limit else { return .doesNotFit(limit: limit) }
            (fitted, size, downscaled) = (temporary, written, wasDownscaled)
        }
        do {
            guard try backups.rewrite(source.backup, withContentsOf: fitted, keepFileAttributes: keepFileAttributes) else {
                return .notFitted
            }
        } catch {
            return .doesNotFit(limit: limit)
        }
        isChanged = true
        if let entry = source.historyEntry { await history?.replaceOptimizedSize(of: entry, with: size, type: .pdf) }
        return .fitted(before: source.originalSize, after: size, limit: limit, downscaled: downscaled)
    }

    private static func size(of file: URL) -> Int? {
        (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? nil
    }
}
