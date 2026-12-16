import Foundation

/// What Convert to GIF (#126) converts: the original of a run's one shrunk MP4 or MOV, where
/// its bytes are now, and what the run did with it.
public struct VideoSource: Equatable, Sendable {
    /// The original video: its backup's copy when the run wrote over the file, or the file itself
    /// when the run wrote a new file in the output folder (#109).
    public let original: URL
    public let type: ImageType
    public let originalSize: Int
    public let preset: QualityPreset
    /// The backup of the file the run wrote, which the GIF takes the place of.
    public let backup: BackupStore.ID
    /// The run's History entry, which shows the GIF once it is written.
    public let historyEntry: HistoryEntry.ID?

    public init(
        original: URL, type: ImageType, originalSize: Int, preset: QualityPreset, backup: BackupStore.ID,
        historyEntry: HistoryEntry.ID?
    ) {
        self.original = original
        self.type = type
        self.originalSize = originalSize
        self.preset = preset
        self.backup = backup
        self.historyEntry = historyEntry
    }
}

/// The result capsule's Convert to GIF (#126) for a run's one shrunk video: the decoder helper
/// turns the original video into an animated GIF at the run's preset (`Engine.convertVideoToGIF`),
/// and the GIF is saved as a conversion is (#159, #122): in place, beside the original under the
/// .gif extension, the original in its backup; in the output folder, as a new file in place of
/// the run's. Undo and History's Restore put the original back and remove the GIF. The GIF goes
/// into a temporary file first, deleted at the end, so Cancel or a failure leaves no GIF.
public actor VideoConverter {
    private let source: VideoSource
    private let backups: BackupStore
    private let engine: any Engine
    private let keepFileAttributes: Bool
    private let history: HistoryStore?
    private var isConverting = false
    /// The GIF is written: a video converts once.
    private var isConverted = false

    /// The run's result's format, the video's: what the capsule's Convert menu converts from.
    public nonisolated let runResultFormat: ImageType

    public init(
        source: VideoSource, backups: BackupStore, engine: any Engine, keepFileAttributes: Bool, history: HistoryStore? = nil
    ) {
        self.source = source
        self.backups = backups
        self.engine = engine
        self.keepFileAttributes = keepFileAttributes
        self.history = history
        runResultFormat = source.type
    }

    /// The converter for a drop's result: nil unless it wrote one video (`videoSource`).
    public init?(
        for result: DroppedFileShrinker.Result, backups: BackupStore, engine: any Engine, keepFileAttributes: Bool,
        history: HistoryStore? = nil
    ) {
        guard let source = result.videoSource else { return nil }
        self.init(source: source, backups: backups, engine: engine, keepFileAttributes: keepFileAttributes, history: history)
    }

    /// Converts the original video to `target`, a GIF, and writes it in place of the run's
    /// result. `.notConverted`, and nothing written, for any other format, while a conversion
    /// runs, after one, when Cancel stops it, or when the file changed since the run; `.failed`
    /// when the helper fails.
    public func convert(to target: ImageType) async -> ConvertResult {
        guard target == .gif, !isConverting, !isConverted else { return .notConverted }
        isConverting = true
        defer { isConverting = false }
        let temporary = FileManager.default.temporaryDirectory
            .appending(path: "scrunch-\(UUID().uuidString).gif", directoryHint: .notDirectory)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let opened = CopiedFile.openRegularFile(source.original),
              FileManager.default.createFile(atPath: temporary.path(percentEncoded: false), contents: nil),
              let output = try? FileHandle(forUpdating: temporary)
        else { return .failed }
        let size: Int
        do throws(EngineFailure) {
            defer {
                try? opened.handle.close()
                try? output.close()
            }
            size = try await engine.convertVideoToGIF(
                input: opened.handle, output: output, type: source.type, quality: source.preset
            )
        } catch {
            if error == .cancelled || Task.isCancelled { return .notConverted }
            if case let .unchanged(reason) = error { return .unchanged(reason) }
            return .failed
        }
        guard !Task.isCancelled else { return .notConverted }
        guard let gif = try? Data(contentsOf: temporary), gif.count == size, size > 0 else { return .failed }
        guard backups.rewrite(source.backup, with: gif, as: .gif, keepFileAttributes: keepFileAttributes) else {
            return .notConverted
        }
        isConverted = true
        if let entry = source.historyEntry { await history?.replaceOptimizedSize(of: entry, with: gif.count, type: .gif) }
        return .converted(before: source.originalSize, after: gif.count, from: source.type, to: .gif, dimensions: nil)
    }
}
