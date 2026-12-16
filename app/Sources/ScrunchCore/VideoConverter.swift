import Foundation
import ScrunchDecoderProtocol
import ScrunchServiceProtocol

/// What Convert to GIF (#126) and to WebM (#130) convert, Remove audio (#127) writes again, and
/// the minus button and Crop (#129) encode again: the original of a run's one MP4 or MOV, shrunk
/// or left as it is, where its bytes are now, and where the result goes.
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
    /// The formats the capsule's Convert menu offers: GIF (#126) and WebM (#130), each when
    /// offered; empty for no Convert.
    public var convertFormats: [ImageType] { offers.convertFormats }
    /// Whether the capsule offers Remove audio (`offersRemoveAudio(facts:outcome:)`).
    public var offersRemoveAudio: Bool { offers.removeAudio }
    /// Whether the capsule offers the minus button and Crop (`offersDownscale(facts:outcome:)`).
    public var offersDownscale: Bool { offers.downscale }

    struct Offers: Equatable, Sendable {
        var convertToGIF: Bool
        var convertToWebM: Bool
        var removeAudio: Bool
        var downscale: Bool

        /// What the capsule offers for a run's one video, with `facts`, that ended with
        /// `outcome`; Convert, to GIF or to WebM, only when `offersConvert`.
        init(facts: VideoFacts, outcome: ClipboardOutcome, offersConvert: Bool = true) {
            convertToGIF = offersConvert && VideoSource.offersConvertToGIF(duration: facts.duration, outcome: outcome)
            convertToWebM = offersConvert && VideoSource.offersConvertToWebM(duration: facts.duration, outcome: outcome)
            removeAudio = VideoSource.offersRemoveAudio(facts: facts, outcome: outcome)
            downscale = VideoSource.offersDownscale(facts: facts, outcome: outcome)
        }

        /// The formats Convert offers, in the menu's order.
        var convertFormats: [ImageType] {
            ResultCapsule.videoConvertFormats.filter { $0 == .gif ? convertToGIF : convertToWebM }
        }

        /// The capsule offers any of them.
        var any: Bool { convertToGIF || convertToWebM || removeAudio || downscale }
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
        /// clipboard in place of `current`, and keeps the original clipboard for Undo. Returns
        /// the copy on the clipboard now, with History's `entry`; nil, and nothing written, after
        /// a new copy; throws when the new copy cannot be saved.
        func replace(
            with result: URL, named name: String, type: ImageType, entry: HistoryEntry.ID?
        ) async throws -> ClipboardCopy? {
            let copy = try store.save(Data(), named: name)
            do {
                let handle = try FileHandle(forWritingTo: copy)
                defer { try? handle.close() }
                try DroppedFileShrinker.copy(result, into: handle)
            } catch {
                store.discard(copy)
                throw error
            }
            guard let written = await ClipboardOptimizer.putCopy(
                copy, in: [0: ShrunkFile(url: copy, image: Data(), type: type)], store: store, pasteboard: pasteboard,
                keeper: keeper, changeCount: changeCount
            ) else { return nil }
            return ClipboardCopy(
                pasteboard: pasteboard, store: store, keeper: keeper, current: copy, changeCount: written,
                historyEntry: entry
            )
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

    /// Whether the capsule offers Convert to WebM (#130) for a video that plays `duration` seconds
    /// and whose run ended with `outcome`: a video shrunk or left as it is (Already optimal, or HDR
    /// left as it is), however long. The encode is slow, so it runs only when the user picks it.
    public static func offersConvertToWebM(duration: Double, outcome: ClipboardOutcome) -> Bool {
        guard duration.isFinite, duration > 0 else { return false }
        switch outcome {
        case .replaced, .unchanged: return true
        default: return false
        }
    }

    /// Whether the capsule offers the minus button and Crop (#129) for a result whose run ended
    /// with `outcome`: a video shrunk or left as it is whose `facts` give its size, and not HDR,
    /// which the 8-bit encode would flatten. An image has no facts, and is offered them by
    /// `ResultDownscaler`.
    public static func offersDownscale(facts: VideoFacts?, outcome: ClipboardOutcome) -> Bool {
        guard let facts, !facts.isHDR, facts.width > 0, facts.height > 0 else { return false }
        switch outcome {
        case .replaced, .unchanged: return true
        default: return false
        }
    }

    /// The size the video shows at, as the helper read it.
    var shownSize: PixelSize { PixelSize(width: facts.width, height: facts.height) }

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

/// The result capsule's Convert for a run's one video, to GIF (#126) or to WebM (#130): the
/// decoder helper turns the original video into an animated GIF (`Engine.convertVideoToGIF`), or
/// into a WebM of AV1 video and Opus sound (`Engine.convertVideoToWebM`), at the run's preset,
/// and the new file is saved as a conversion is (#159, #122): in place, beside the original under
/// the .gif or .webm extension, the original in its backup; in the output folder, as a new file,
/// in place of the run's if it wrote one. Undo and History's Restore put the original back and
/// remove the new file. It goes into a temporary file first, deleted at the end, so Cancel or a
/// failure leaves no GIF or WebM, and the original as it was. It runs only when the user picks it.
///
/// Its Remove audio (#127) has the helper write the result again without its audio tracks, and
/// the new file takes the result's place where it went: the user file, written over or in the
/// output folder, or the copy on the clipboard. Undo puts the original back. A video the run
/// left as it is gets a backup and a History entry of its own, as for a GIF.
///
/// Its minus button and Crop (#129) have the helper encode the run's original video again at
/// the next `DownscaleSteps` share, or cropped to a `CropRatio`, at the run's preset; the two
/// combine as for an image (`ResultDownscaler`). Each new file takes the last one's place, as
/// Remove audio's does, and Undo puts the original back. Cancel leaves the last result.
public actor VideoConverter {
    private let source: VideoSource
    private let backups: BackupStore
    private let engine: any Engine
    private let keepFileAttributes: Bool
    private let history: HistoryStore?
    /// Held while each action runs, until its result is placed, so the Mac does not idle-sleep
    /// (#132).
    private let keepAwake: KeepAwake
    /// Convert (to GIF or WebM) or Remove audio runs: one action at a time.
    private var isWorking = false
    /// Convert (to GIF or WebM) or Remove audio wrote its result: a video gets one of them, once.
    private var hasActed = false
    /// Where the result is now: the run's, until the first press or crop (#129) of a video the
    /// run left as it is, or of a copied video, puts a new one somewhere else.
    private var destination: VideoSource.Destination
    /// The original each press and crop starts from: `source.original`, until the first press
    /// of a video the run left as it is moves it into a backup of its own.
    private var original: URL
    private var steps = DownscaleSteps()
    /// The part of the original each press keeps (#118), as it shows; nil for all of it.
    private var crop: PixelRect?
    /// A press or a crop wrote its result: Convert to GIF and Remove audio, which start from the
    /// run's video, are no longer offered.
    private var isResized = false
    /// What Undo puts back: the run's file, or, once a video the run left as it is was
    /// converted, the GIF's or WebM's. Nil until then.
    public private(set) var userFileRun: HistoryStore.UserFileRun?

    public init(
        source: VideoSource, backups: BackupStore, engine: any Engine, keepFileAttributes: Bool, history: HistoryStore? = nil,
        keepAwake: KeepAwake = .forVideos
    ) {
        self.keepAwake = keepAwake
        self.source = source
        self.backups = backups
        self.engine = engine
        self.keepFileAttributes = keepFileAttributes
        self.history = history
        destination = source.destination
        original = source.original
        if case let .result(backup, _) = source.destination {
            userFileRun = HistoryStore.UserFileRun(backup: backup, originalType: source.type)
        }
    }

    /// Converts the original video to `target`, a GIF or a WebM that `source.convertFormats`
    /// offers, and saves it. `.notConverted`, and nothing written, for any other format, while a
    /// conversion runs, after one, when Cancel stops it, or when the file changed since the run;
    /// `.refused` when something already has the new file's name; `.failed` when the helper fails.
    public func convert(to target: ImageType) async -> ConvertResult {
        await keepAwake.run { await convertBody(to: target) }
    }

    /// The body of `convert(to:)`, run with the keep-awake held (#132).
    private func convertBody(to target: ImageType) async -> ConvertResult {
        guard source.convertFormats.contains(target), !isWorking, !hasActed, !isResized else { return .notConverted }
        isWorking = true
        defer { isWorking = false }
        let temporary = FileManager.default.temporaryDirectory
            .appending(path: "scrunch-\(UUID().uuidString).\(target.fileExtension)", directoryHint: .notDirectory)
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
            size = target == .webm
                ? try await engine.convertVideoToWebM(
                    input: opened.handle, output: output, type: source.type, quality: source.preset,
                    facts: source.facts
                )
                : try await engine.convertVideoToGIF(
                    input: opened.handle, output: output, type: source.type, quality: source.preset
                )
        } catch {
            if error == .cancelled || Task.isCancelled { return .notConverted }
            if case let .unchanged(reason) = error { return .unchanged(reason) }
            return .failed
        }
        guard !Task.isCancelled else { return .notConverted }
        // Mapped, not read into memory: a long video's WebM can be large.
        guard let converted = try? Data(contentsOf: temporary, options: .alwaysMapped), converted.count == size,
              size > 0 else { return .failed }
        switch source.destination {
        case let .result(backup, entry):
            guard backups.rewrite(backup, with: converted, as: target, keepFileAttributes: keepFileAttributes) else {
                return .notConverted
            }
            if let entry { await history?.replaceOptimizedSize(of: entry, with: converted.count, type: target) }
        case let .original(placement):
            let backup: BackupStore.ID
            do {
                backup = try placement.place(converted, as: target, keepFileAttributes: keepFileAttributes)
            } catch BackupStore.Failure.convertedFileNotWritten {
                return .refused(.convertedFileNotWritten)
            } catch {
                return .failed
            }
            history?.recordSizesLater(
                originalSize: source.originalSize, type: source.type, optimizedSize: converted.count, optimizedType: target,
                preset: source.preset, backup: backup
            )
            userFileRun = HistoryStore.UserFileRun(backup: backup, originalType: source.type)
        case .clipboard:
            // A copied video is never offered Convert: the guard above returned.
            preconditionFailure("a copied video is not offered Convert")
        }
        hasActed = true
        return .converted(
            before: source.originalSize, after: converted.count, from: source.type, to: target, dimensions: nil,
            toSDR: source.facts.isHDR
        )
    }

    /// Remove audio (#127): writes the result again without its audio tracks, and puts it where
    /// the result went. `.notRemoved`, and nothing written, for a video with no audio, while an
    /// action runs, after one, when Cancel stops it, or when the file or the clipboard changed
    /// since the run; `.failed` when the helper fails, or its video cannot be put in the result's
    /// place.
    public func removeAudio() async -> AudioRemovalResult {
        await keepAwake.run { await removeAudioBody() }
    }

    /// The body of `removeAudio()`, run with the keep-awake held (#132).
    private func removeAudioBody() async -> AudioRemovalResult {
        guard source.offersRemoveAudio, !isWorking, !hasActed, !isResized else { return .notRemoved }
        isWorking = true
        defer { isWorking = false }
        // The result as the user has it now: the run's file, or the video it left as it is.
        let input: FileHandle? = switch destination {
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
        guard size > 0, Self.size(of: temporary) == size else { return .failed }
        switch await place(temporary, size: size) {
        case .placed: break
        case .changed: return .notRemoved
        case .failed: return .failed
        }
        hasActed = true
        return .removed(before: source.originalSize, after: size)
    }

    /// The minus button (#129): encodes the original again at the next share of its size, with
    /// the last crop, and puts it where the result is. Nil, and the step stays, at the last step,
    /// while an action runs, after Convert to GIF or Remove audio, when Cancel stops it, when the
    /// helper fails, or when the file or the clipboard changed since the run.
    public func press() async -> ResultDownscaler.Pressed? {
        guard let share = steps.next else { return nil }
        return await downscale(toShare: share)
    }

    /// A number key (#117): as `press`, to `share` (10 to 90) percent of the original's width
    /// and height. The next press goes on from `share`.
    public func downscale(toShare share: Int) async -> ResultDownscaler.Pressed? {
        guard let written = await resize(crop: crop, percent: share) else { return nil }
        steps.jump(to: share)
        return pressed(written)
    }

    /// Crop (#129): encodes the original again cropped to the largest centred part with `ratio`,
    /// at the share the minus button reached, as `press` does. Nil, and nothing written, when the
    /// result has that ratio already, and as for `press`.
    public func crop(to ratio: CropRatio) async -> ResultDownscaler.Pressed? {
        let rect = ratio.rect(in: source.shownSize)
        guard rect != crop, let written = await resize(crop: rect, percent: steps.percent) else { return nil }
        crop = rect
        return pressed(written)
    }

    private func pressed(_ written: (size: Int, dimensions: PixelSize)) -> ResultDownscaler.Pressed {
        ResultDownscaler.Pressed(
            originalSize: source.originalSize, size: written.size, width: written.dimensions.width,
            height: written.dimensions.height, canDownscale: steps.canPress
        )
    }

    /// Has the helper encode the original again cropped to `crop` and at `percent` of its size,
    /// with even sides (`PixelSize.videoSize`), and puts it where the result is. Returns its size
    /// in bytes and in pixels; nil, and nothing written, as `press` says.
    private func resize(crop: PixelRect?, percent: Int) async -> (size: Int, dimensions: PixelSize)? {
        await keepAwake.run {
            guard source.offersDownscale, !isWorking, !hasActed else { return nil }
            isWorking = true
            defer { isWorking = false }
            let dimensions = source.shownSize.videoSize(croppedTo: crop, percent: percent)
            let temporary = FileManager.default.temporaryDirectory
                .appending(path: "scrunch-\(UUID().uuidString).\(source.type.fileExtension)", directoryHint: .notDirectory)
            defer { try? FileManager.default.removeItem(at: temporary) }
            guard let opened = CopiedFile.openRegularFile(original),
                  FileManager.default.createFile(atPath: temporary.path(percentEncoded: false), contents: nil),
                  let output = try? FileHandle(forUpdating: temporary)
            else { return nil }
            let result: VideoResult
            do throws(EngineFailure) {
                defer {
                    try? opened.handle.close()
                    try? output.close()
                }
                result = try await engine.resizeVideo(
                    input: opened.handle, output: output, type: source.type, quality: source.preset, metadata: source.metadata,
                    size: dimensions, crop: crop
                )
            } catch {
                return nil
            }
            guard !Task.isCancelled, result.size > 0, Self.size(of: temporary) == result.size,
                  await place(temporary, size: result.size) == .placed
            else { return nil }
            isResized = true
            return (result.size, dimensions)
        }
    }

    /// What `place` did.
    private enum Placement {
        case placed
        /// Nothing written: the file or the clipboard changed since the run.
        case changed
        /// The video could not be put in the result's place.
        case failed
    }

    /// Puts the video at `temporary`, of `size` bytes, where the result is now, and History's
    /// entry shows it: over the file Scrunch wrote, keeping its backup; over a video the run left
    /// as it is after a backup of its own, or as a new file in the output folder; or as a new copy
    /// on the clipboard. The result is then there, for the next press.
    private func place(_ temporary: URL, size: Int) async -> Placement {
        switch destination {
        case let .result(backup, entry):
            do {
                guard try backups.rewrite(backup, withContentsOf: temporary, keepFileAttributes: keepFileAttributes) else {
                    return .changed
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
            let entry = history?.recordSizesLater(
                originalSize: source.originalSize, type: source.type, optimizedSize: size, preset: source.preset,
                backup: backup
            )
            userFileRun = HistoryStore.UserFileRun(backup: backup, originalType: source.type)
            destination = .result(backup: backup, historyEntry: entry)
            // In place, the file now holds the new video; its original is in the backup.
            if placement.folder == nil, let copy = backups.originalCopyURL(of: backup) { original = copy }
        case let .clipboard(copy):
            let placed: VideoSource.ClipboardCopy?
            do {
                placed = try await copy.replace(
                    with: temporary, named: source.original.lastPathComponent, type: source.type, entry: copy.historyEntry
                )
            } catch {
                return .failed
            }
            guard var placed else { return .changed }
            if let entry = copy.historyEntry {
                await history?.replaceOptimizedSize(of: entry, with: size, type: source.type)
            } else {
                let entry = history?.recordSizesLater(
                    originalSize: source.originalSize, type: source.type, optimizedSize: size, preset: source.preset,
                    originalFile: source.original
                )
                placed = VideoSource.ClipboardCopy(
                    pasteboard: placed.pasteboard, store: placed.store, keeper: placed.keeper, current: placed.current,
                    changeCount: placed.changeCount, historyEntry: entry
                )
            }
            destination = .clipboard(placed)
        }
        return .placed
    }

    private static func size(of file: URL) -> Int? {
        (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? nil
    }
}
