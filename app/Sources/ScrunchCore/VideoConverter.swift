import Foundation
import ScrunchDecoderProtocol

/// What Convert to GIF (#126) converts: the original of a run's one MP4 or MOV, shrunk or left
/// as it is, where its bytes are now, and where the GIF goes.
public struct VideoSource: Equatable, Sendable {
    /// The original video: its backup's copy when the run wrote over the file, or the file itself
    /// when the run wrote a new file in the output folder (#109) or left the file as it is.
    public let original: URL
    public let type: ImageType
    public let originalSize: Int
    public let preset: QualityPreset
    /// How long the original plays, and whether it is HDR: a GIF of an HDR video is SDR.
    public let facts: VideoFacts
    let destination: Destination

    /// Where the GIF goes.
    enum Destination: Equatable, Sendable {
        /// The run wrote the video, with `backup` and History's `historyEntry`: the GIF takes the
        /// written file's place, and the entry shows it.
        case result(backup: BackupStore.ID, historyEntry: HistoryEntry.ID?)
        /// The run left the video as it is: the GIF is saved for it as a file in another format
        /// is (#159), with a backup and a History entry of its own.
        case original(DroppedFileShrinker.GIFPlacement)
    }

    init(
        original: URL, type: ImageType, originalSize: Int, preset: QualityPreset, facts: VideoFacts,
        destination: Destination
    ) {
        self.original = original
        self.type = type
        self.originalSize = originalSize
        self.preset = preset
        self.facts = facts
        self.destination = destination
    }

    /// Whether the capsule offers Convert to GIF for a video that plays `duration` seconds and
    /// whose run ended with `outcome`: a video shrunk or left as it is (Already optimal, or HDR
    /// left as it is) of at most `DecoderHelper.gifMaximumDuration`. A longer video's frames
    /// would not fit in memory.
    public static func offersConvertToGIF(duration: Double, outcome: ClipboardOutcome) -> Bool {
        guard duration.isFinite, duration > 0, duration <= DecoderHelper.gifMaximumDuration else { return false }
        switch outcome {
        case .replaced, .unchanged: return true
        default: return false
        }
    }
}

/// The result capsule's Convert to GIF (#126) for a run's one video: the decoder helper turns
/// the original video into an animated GIF at the run's preset (`Engine.convertVideoToGIF`),
/// and the GIF is saved as a conversion is (#159, #122): in place, beside the original under the
/// .gif extension, the original in its backup; in the output folder, as a new file, in place of
/// the run's if it wrote one. Undo and History's Restore put the original back and remove the
/// GIF. The GIF goes into a temporary file first, deleted at the end, so Cancel or a failure
/// leaves no GIF, and the original as it was.
public actor VideoConverter {
    private let source: VideoSource
    private let backups: BackupStore
    private let engine: any Engine
    private let keepFileAttributes: Bool
    private let history: HistoryStore?
    private var isConverting = false
    /// The GIF is written: a video converts once.
    private var isConverted = false
    /// What Undo puts back: the run's file, or, once a video the run left as it is was
    /// converted, the GIF's. Nil until then.
    public private(set) var userFileRun: HistoryStore.UserFileRun?

    /// The video's format: what the capsule's Convert menu converts from.
    public nonisolated let videoType: ImageType

    public init(
        source: VideoSource, backups: BackupStore, engine: any Engine, keepFileAttributes: Bool, history: HistoryStore? = nil
    ) {
        self.source = source
        self.backups = backups
        self.engine = engine
        self.keepFileAttributes = keepFileAttributes
        self.history = history
        videoType = source.type
        if case let .result(backup, _) = source.destination {
            userFileRun = HistoryStore.UserFileRun(backup: backup, originalType: source.type)
        }
    }

    /// Converts the original video to `target`, a GIF, and saves it. `.notConverted`, and
    /// nothing written, for any other format, while a conversion runs, after one, when Cancel
    /// stops it, or when the file changed since the run; `.refused` when something already has
    /// the GIF's name; `.failed` when the helper fails.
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
        switch source.destination {
        case let .result(backup, entry):
            guard backups.rewrite(backup, with: gif, as: .gif, keepFileAttributes: keepFileAttributes) else {
                return .notConverted
            }
            if let entry { await history?.replaceOptimizedSize(of: entry, with: gif.count, type: .gif) }
        case let .original(placement):
            let backup: BackupStore.ID
            do {
                backup = try placement.place(gif, as: .gif, keepFileAttributes: keepFileAttributes)
            } catch BackupStore.Failure.convertedFileNotWritten {
                return .refused(.convertedFileNotWritten)
            } catch {
                return .failed
            }
            history?.recordSizesLater(
                originalSize: source.originalSize, type: source.type, optimizedSize: gif.count, optimizedType: .gif,
                preset: source.preset, backup: backup
            )
            userFileRun = HistoryStore.UserFileRun(backup: backup, originalType: source.type)
        }
        isConverted = true
        return .converted(
            before: source.originalSize, after: gif.count, from: source.type, to: .gif, dimensions: nil,
            toSDR: source.facts.isHDR
        )
    }
}
