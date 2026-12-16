import Foundation
import ScrunchDecoderProtocol
import ScrunchServiceProtocol

/// What Convert to GIF (#126) converts and Remove audio (#127) writes again: the original of a
/// run's one MP4 or MOV, shrunk or left as it is, where its bytes are now, and where the result
/// goes.
public struct VideoSource: Equatable, Sendable {
    /// The original video: its backup's copy when the run wrote over the file, or the file itself
    /// when the run wrote a new file in the output folder (#109) or left the file as it is.
    public let original: URL
    public let type: ImageType
    public let originalSize: Int
    public let preset: QualityPreset
    /// What the run's metadata policy keeps: Remove audio's video keeps the same (#127).
    public let metadata: MetadataPolicy
    /// How long the original plays, and whether it is HDR: a GIF of an HDR video is SDR.
    public let facts: VideoFacts
    /// Which of the capsule's video actions the result offers.
    let offers: Offers
    let destination: Destination

    /// Whether the capsule offers Convert to GIF (`offersConvertToGIF(duration:outcome:)`).
    public var offersConvertToGIF: Bool { offers.convertToGIF }
    /// Whether the capsule offers Remove audio (`offersRemoveAudio(facts:outcome:)`).
    public var offersRemoveAudio: Bool { offers.removeAudio }

    struct Offers: Equatable, Sendable {
        var convertToGIF: Bool
        var removeAudio: Bool
    }

    /// Where the result goes.
    enum Destination: Equatable, Sendable {
        /// The run wrote the video, with `backup` and History's `historyEntry`: the GIF takes the
        /// written file's place, and the entry shows it.
        case result(backup: BackupStore.ID, historyEntry: HistoryEntry.ID?)
        /// The run left the video as it is: the GIF is saved for it as a file in another format
        /// is (#159), with a backup and a History entry of its own.
        case original(DroppedFileShrinker.VideoPlacement)
        /// A copied video (#125): the new file takes the clipboard's file's place (#127).
        case clipboard(ClipboardCopy)
    }

    /// A copied video's file on the clipboard after the run, and what puts a new one in its
    /// place: the run's shrunk copy, or the copied file itself when the run left it as it is.
    struct ClipboardCopy: Equatable, Sendable {
        let pasteboard: any Pasteboard
        let store: ShrunkCopyStore
        /// Keeps the original clipboard for Undo.
        let keeper: OriginalKeeper
        /// The file the clipboard holds now.
        let current: URL
        /// The clipboard's change count right after the run: a new copy since leaves it alone.
        let changeCount: Int
        /// History's entry of the run's copy; nil when the run left the file as it is.
        let historyEntry: HistoryEntry.ID?

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.store === rhs.store && lhs.keeper === rhs.keeper && lhs.current == rhs.current
                && lhs.changeCount == rhs.changeCount && lhs.historyEntry == rhs.historyEntry
        }

        /// Puts a new copy of the file at `result`, a video in `type` named as `name`, on the
        /// clipboard in place of `current`, and keeps the original clipboard for Undo. False, and
        /// nothing written, after a new copy; throws when the new copy cannot be saved.
        func replace(with result: URL, named name: String, type: ImageType) async throws -> Bool {
            let copy = try store.save(Data(), named: name)
            do {
                let handle = try FileHandle(forWritingTo: copy)
                defer { try? handle.close() }
                try DroppedFileShrinker.copy(result, into: handle)
            } catch {
                store.discard(copy)
                throw error
            }
            return await ClipboardOptimizer.writeCopy(
                copy, in: [0: ShrunkFile(url: copy, image: Data(), type: type)], store: store, pasteboard: pasteboard,
                keeper: keeper, changeCount: changeCount
            ) != nil
        }
    }

    init(
        original: URL, type: ImageType, originalSize: Int, preset: QualityPreset, metadata: MetadataPolicy,
        facts: VideoFacts, offers: Offers, destination: Destination
    ) {
        self.original = original
        self.type = type
        self.originalSize = originalSize
        self.preset = preset
        self.metadata = metadata
        self.facts = facts
        self.offers = offers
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

    /// Whether the capsule offers Remove audio (#127) for a result whose run ended with
    /// `outcome`: a video shrunk or left as it is whose `facts` say it has audio. An image has no
    /// facts, and is never offered it.
    public static func offersRemoveAudio(facts: VideoFacts?, outcome: ClipboardOutcome) -> Bool {
        guard facts?.hasAudio == true else { return false }
        switch outcome {
        case .replaced, .unchanged: return true
        default: return false
        }
    }
}

/// What Remove audio (#127) did.
public enum AudioRemovalResult: Equatable, Sendable {
    /// The video was written again without audio: `before`, the original's size, and `after`,
    /// the new file's.
    case removed(before: Int, after: Int)
    /// The helper failed, or its video could not be put in the result's place; the result is as
    /// it was.
    case failed
    /// Nothing was written, and nothing changed: the video has no audio, the file or the
    /// clipboard changed since the run, another action ran, or Cancel stopped it.
    case notRemoved
}

/// The result capsule's Convert to GIF (#126) for a run's one video: the decoder helper turns
/// the original video into an animated GIF at the run's preset (`Engine.convertVideoToGIF`),
/// and the GIF is saved as a conversion is (#159, #122): in place, beside the original under the
/// .gif extension, the original in its backup; in the output folder, as a new file, in place of
/// the run's if it wrote one. Undo and History's Restore put the original back and remove the
/// GIF. The GIF goes into a temporary file first, deleted at the end, so Cancel or a failure
/// leaves no GIF, and the original as it was.
///
/// Its Remove audio (#127) has the helper write the result again without its audio tracks, and
/// the new file takes the result's place where it went: the user file, written over or in the
/// output folder, or the copy on the clipboard. Undo puts the original back. A video the run
/// left as it is gets a backup and a History entry of its own, as for a GIF.
public actor VideoConverter {
    private let source: VideoSource
    private let backups: BackupStore
    private let engine: any Engine
    private let keepFileAttributes: Bool
    private let history: HistoryStore?
    /// Convert to GIF or Remove audio runs: one action at a time.
    private var isWorking = false
    /// Convert to GIF or Remove audio wrote its result: a video gets one of them, once.
    private var hasActed = false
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
        guard target == .gif, source.offersConvertToGIF, !isWorking, !hasActed else { return .notConverted }
        isWorking = true
        defer { isWorking = false }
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
        case .clipboard:
            // A copied video is never offered Convert to GIF: the guard above returned.
            preconditionFailure("a copied video is not offered Convert to GIF")
        }
        hasActed = true
        return .converted(
            before: source.originalSize, after: gif.count, from: source.type, to: .gif, dimensions: nil,
            toSDR: source.facts.isHDR
        )
    }

    /// Remove audio (#127): writes the result again without its audio tracks, and puts it where
    /// the result went. `.notRemoved`, and nothing written, for a video with no audio, while an
    /// action runs, after one, when Cancel stops it, or when the file or the clipboard changed
    /// since the run; `.failed` when the helper fails, or its video cannot be put in the result's
    /// place.
    public func removeAudio() async -> AudioRemovalResult {
        guard source.offersRemoveAudio, !isWorking, !hasActed else { return .notRemoved }
        isWorking = true
        defer { isWorking = false }
        // The result as the user has it now: the run's file, or the video it left as it is.
        let input: FileHandle? = switch source.destination {
        case let .result(backup, _): backups.openWrittenFile(backup)
        case .original: CopiedFile.openRegularFile(source.original)?.handle
        case let .clipboard(copy): CopiedFile.openRegularFile(copy.current)?.handle
        }
        guard let input else { return .notRemoved }
        let temporary = FileManager.default.temporaryDirectory
            .appending(path: "scrunch-\(UUID().uuidString).\(source.type.fileExtension)", directoryHint: .notDirectory)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard FileManager.default.createFile(atPath: temporary.path(percentEncoded: false), contents: nil),
              let output = try? FileHandle(forUpdating: temporary)
        else {
            try? input.close()
            return .failed
        }
        let size: Int
        do throws(EngineFailure) {
            defer {
                try? input.close()
                try? output.close()
            }
            size = try await engine.removeAudio(input: input, output: output, type: source.type, metadata: source.metadata)
        } catch {
            return error == .cancelled || Task.isCancelled ? .notRemoved : .failed
        }
        guard !Task.isCancelled else { return .notRemoved }
        let written = (try? temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? nil
        guard size > 0, written == size else { return .failed }
        switch source.destination {
        case let .result(backup, entry):
            do {
                guard try backups.rewrite(backup, withContentsOf: temporary, keepFileAttributes: keepFileAttributes) else {
                    return .notRemoved
                }
            } catch {
                return .failed
            }
            if let entry { await history?.replaceOptimizedSize(of: entry, with: size, type: source.type) }
        case let .original(placement):
            let backup: BackupStore.ID
            do {
                backup = try placement.placeFile(temporary, keepFileAttributes: keepFileAttributes)
            } catch {
                return .failed
            }
            history?.recordSizesLater(
                originalSize: source.originalSize, type: source.type, optimizedSize: size, preset: source.preset,
                backup: backup
            )
            userFileRun = HistoryStore.UserFileRun(backup: backup, originalType: source.type)
        case let .clipboard(copy):
            do {
                guard try await copy.replace(with: temporary, named: source.original.lastPathComponent, type: source.type) else {
                    return .notRemoved
                }
            } catch {
                return .failed
            }
            if let entry = copy.historyEntry {
                await history?.replaceOptimizedSize(of: entry, with: size, type: source.type)
            } else {
                history?.recordSizesLater(
                    originalSize: source.originalSize, type: source.type, optimizedSize: size, preset: source.preset,
                    originalFile: source.original
                )
            }
        }
        hasActed = true
        return .removed(before: source.originalSize, after: size)
    }
}
