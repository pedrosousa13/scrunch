import Foundation
import ScrunchDecoderProtocol
import ScrunchServiceProtocol
import Synchronization

/// Shrinks the files dropped on the menu bar icon, in place (#103). Each dropped item gets the
/// same decision as a copied file (`CopiedFile`, `ClipboardPolicy.decideCopiedFiles`): each
/// PNG or JPEG shrinks, every other item is skipped. A PDF (#134) shrinks too, through file
/// handles (`shrinkThroughHandles`), as an MP4 or MOV (#125) does. A shrunk file is written
/// over in the same file (same inode), only when it got smaller, after its original is saved in
/// the backup store. Drops run one after another, in the order they came, each file in drop
/// order with its own full search; there is no cap on the number of files. With an output format
/// (#159), a file is saved in that format under its extension instead: beside its original,
/// which goes to the backup store and is removed, or in the output folder.
///
/// A drop has no source app, so no app rule applies, and paused automatic mode does not stop
/// it: a drop is the user's own action.
public final class DroppedFileShrinker: Sendable {
    /// What one drop did: its outcome, shown as a copied file's is, and the user files it wrote
    /// over, in drop order, for the capsule's Undo.
    public struct Result: Equatable, Sendable {
        public let outcome: ClipboardOutcome
        public let userFileRuns: [HistoryStore.UserFileRun]
        /// What the capsule's minus button downscales (#116): the drop's one file, when it wrote
        /// exactly one, in its own format and not HDR. Nil otherwise.
        public var downscaleSource: DownscaleSource?
        /// What the capsule's Convert to GIF (#126) converts, and Remove audio (#127), the minus
        /// button and Crop (#129) write again: the drop's one file, when it is a video it shrank
        /// or left as it is that offers any of them. Nil otherwise.
        public var videoSource: VideoSource?
        /// What the capsule's Shrink anyway (#135) shrinks: the drop's one file, a PDF left as it
        /// is for its signature. Nil otherwise, and for a **Watched folder**, which shows no
        /// capsule for it.
        public var signedPDF: SignedPDF?
        /// What the capsule's Fit under (#136) fits: the drop's one file, a PDF it shrank or left
        /// as it is, already optimal. Nil otherwise.
        public var pdfSource: PDFSource?
        /// Whether the result shows a capsule: not a **Watched folder**'s signed PDF (#135),
        /// which is skipped silently, with the skip in History.
        public var showsCapsule = true
    }

    /// A PDF a drop left as it is for its digital signature (#135), and the options of that
    /// drop, for Shrink anyway (`shrinkAnyway(_:)`).
    public struct SignedPDF: Equatable, Sendable {
        public let file: URL
        let options: Options
    }

    /// The settings one drop runs with, read when it comes.
    public struct Options: Equatable, Sendable {
        public var quality: QualityPreset
        public var metadata: MetadataPolicy
        /// The encoder choices (#198), for every engine request of the drop. With "Shrink HDR
        /// images" (#171) off, an HDR image is not written, as before #171.
        public var encoders: EncoderSwitches
        /// "Keep file dates and tags" (#110): a file written over keeps its Finder **Tags** and
        /// dates; a new file in the output folder gets its original's Tags, creation date and
        /// modification date.
        public var keepFileAttributes: Bool
        /// Save shrunk files (#109): where each shrunk file goes.
        public var destination: ShrunkFileDestination
        /// "Skip files Scrunch already shrank" (#115): a file with Scrunch's mark that still
        /// matches (`ShrunkMark`) is skipped. Off, it shrinks again.
        public var skipShrunkFiles: Bool
        /// The preset's output format (#159): a file shrunk into another format is saved under
        /// that format's extension.
        public var outputFormat: OutputFormat
        /// Maximum size (#119): a file over it is capped (`MaximumSizeLimit`). Nil, Off: every
        /// request is as before.
        public var maximumSize: MaximumSize?
        /// Resize Images (#142): the size each image gets, in place of Maximum size. Nil: none.
        public var resize: ResizeSize?
        /// Convert Files (#142): a file converted to the output format is kept even when it is
        /// larger: the user picked the format. Off, a conversion is kept only when smaller.
        public var keepsLargerConversion = false
        /// Shrink anyway (#135): a digitally signed PDF is shrunk too, and its signature becomes
        /// invalid. Off, it is skipped, "Skipped: signed PDF".
        public var shrinkSignedPDFs = false
        /// The run is a **Watched folder**'s (#108): a signed PDF (#135) is skipped with no
        /// capsule, and History records the skip.
        public var isWatchedFolder = false

        public init(
            quality: QualityPreset, metadata: MetadataPolicy, encoders: EncoderSwitches, keepFileAttributes: Bool,
            destination: ShrunkFileDestination, skipShrunkFiles: Bool = true, outputFormat: OutputFormat = .sameAsOriginal,
            maximumSize: MaximumSize? = nil
        ) {
            self.quality = quality
            self.metadata = metadata
            self.encoders = encoders
            self.keepFileAttributes = keepFileAttributes
            self.destination = destination
            self.skipShrunkFiles = skipShrunkFiles
            self.outputFormat = outputFormat
            self.maximumSize = maximumSize
        }

        /// The options of a run of files the user sent, from Settings' preset, metadata policy,
        /// encoder choices (`Settings.encoderSwitches(in:)`), "Keep file dates and tags", Save
        /// shrunk files, "Skip files Scrunch already shrank", the preset's output format (#159)
        /// and Maximum size (#119), read now. The one place that makes `Options` from Settings, so
        /// every source stays the same. `alwaysInPlace`: written in place, whatever Save shrunk
        /// files says.
        public init(settings: Settings, alwaysInPlace: Bool = false) {
            self.init(
                quality: settings.quality, metadata: settings.metadata, encoders: settings.encoderSwitches(),
                keepFileAttributes: settings.keepFileDatesAndTags,
                destination: alwaysInPlace ? .inPlace : settings.destination, skipShrunkFiles: settings.skipShrunkFiles,
                outputFormat: settings.outputFormat(for: settings.quality), maximumSize: settings.maximumSize
            )
        }

        /// The options of a new file in `watchedFolder` (#108): as `init(settings:)`, in place,
        /// at the folder's preset and output format (#144). A choice at Default follows Settings:
        /// with a preset and no format, the folder takes that preset's output format. Nil, a
        /// folder no longer in the list: Settings' preset and format.
        public init(settings: Settings, watchedFolder: WatchedFolder?) {
            self.init(settings: settings, alwaysInPlace: true)
            isWatchedFolder = true
            if let preset = watchedFolder?.preset {
                quality = preset
                outputFormat = settings.outputFormat(for: preset)
            }
            if let format = watchedFolder?.format { outputFormat = format }
        }
    }

    /// A file the app has only open handles to, from another process over the local interface
    /// (#141): no path, so no backup of the app's, no output folder and no **Shrunk mark**.
    /// `input` is open for reading. The shrunk file is written into `output`, a new, empty file,
    /// only when it is smaller. With `takesNewFormat`, in another format when the options' output
    /// format, or a sound's own (#139), says so, and the caller names it (#256); otherwise such a
    /// file is skipped. `commandLine`: the backup the scrunch command made of it in its own
    /// folder (#256), for History.
    public struct OpenFile: Sendable {
        public let input: FileHandle
        public let output: FileHandle
        public let takesNewFormat: Bool
        public let commandLine: HistoryEntry.CommandLineBackup?

        public init(
            input: FileHandle, output: FileHandle, takesNewFormat: Bool = false, commandLine: HistoryEntry.CommandLineBackup? = nil
        ) {
            self.input = input
            self.output = output
            self.takesNewFormat = takesNewFormat
            self.commandLine = commandLine
        }
    }

    /// A new file a Shortcuts action (#142) gets back: `data`, in `type`.
    public struct NewFile: Equatable, Sendable {
        public let data: Data
        public let type: ImageType
    }

    /// What one file a Shortcuts action (#142) sent came to.
    public enum Returned: Sendable {
        /// The new file.
        case file(NewFile)
        /// Shrunk, but left as it was: the outcome says why.
        case unchanged(ClipboardOutcome)
        /// Not a file the action takes: left as it was.
        case refused(Refusal)
    }

    /// Why a Shortcuts action (#142) did not take a file.
    public enum Refusal: Equatable, Sendable {
        /// A sound (#139): the actions take images only.
        case notAnImage
        /// Convert Files: the file does not come out in `format`; a GIF (#131) stays a GIF.
        case notConvertible(to: ImageType)
        /// Resize Images: the image is already at or under the size asked.
        case withinSize
        /// Resize Images: the engine does not resize it (an HDR, animated, multi-page or CMYK
        /// image).
        case notResizable

        /// Why the file was not taken, for the action's summary and for a convert or resize over
        /// the local interface (#146).
        var text: String {
            switch self {
            case .notAnImage: "not an image"
            case let .notConvertible(format): "cannot be converted to \(format.name)"
            case .withinSize: "already at or under that size"
            case .notResizable: "cannot be resized"
            }
        }
    }

    private let engine: any Engine
    private let backups: BackupStore
    private let access: any BackupFileAccess
    private let history: HistoryStore?
    private let write: @Sendable (Data, URL) throws -> Void
    /// Held while each video is shrunk and its result placed, so the Mac does not idle-sleep
    /// (#132).
    private let keepAwake: KeepAwake
    /// Runs when `cancel()` finds a write in progress and is about to wait for it; a test's seam
    /// to end that write only once Cancel waits (#192).
    private let cancelWaitsForAWrite: @Sendable () -> Void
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
    ///   - access: resolves the bookmark of the output folder (#109) and holds access to it.
    ///   - keepAwake: held while each video is shrunk and its result placed (#132). Tests pass one
    ///     with a fake activity.
    public convenience init(
        engine: any Engine, backups: BackupStore, history: HistoryStore? = nil,
        write: @escaping @Sendable (Data, URL) throws -> Void = DroppedFileShrinker.writeInPlace,
        access: any BackupFileAccess = SecurityScopedFileAccess(), keepAwake: KeepAwake = .forVideos
    ) {
        self.init(
            engine: engine, backups: backups, history: history, write: write, access: access, keepAwake: keepAwake,
            cancelWaitsForAWrite: {}
        )
    }

    init(
        engine: any Engine, backups: BackupStore, history: HistoryStore?,
        write: @escaping @Sendable (Data, URL) throws -> Void, access: any BackupFileAccess,
        keepAwake: KeepAwake = .forVideos, cancelWaitsForAWrite: @escaping @Sendable () -> Void
    ) {
        self.engine = engine
        self.backups = backups
        self.access = access
        self.history = history
        self.write = write
        self.keepAwake = keepAwake
        self.cancelWaitsForAWrite = cancelWaitsForAWrite
    }

    /// Writes `data` over `file` in the same file: truncates it and writes, so the file keeps its
    /// inode, and Restore finds it as Scrunch left it (`BackupStore.backUp`).
    public static func writeInPlace(_ data: Data, into file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: data)
    }

    /// Writes `data` as a new file named `name` in `folder` (#109), and returns it. The bytes go
    /// into a hidden temporary file in `folder` first, which then gets the final name with a
    /// rename that never replaces a file, so a crash part way leaves no part-written file under a
    /// name the user sees. When the name is taken, " 2", " 3" and so on go before the extension;
    /// nothing is overwritten. Any failure deletes the temporary file and throws. `writeBytes`
    /// writes into the temporary file; tests inject it.
    public static func writeNew(
        _ data: Data, named name: String, in folder: URL,
        writeBytes: (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }
    ) throws -> URL {
        let temporary = folder.appending(path: ".\(name).scrunch-\(UUID().uuidString)", directoryHint: .notDirectory)
        let temporaryPath = temporary.path(percentEncoded: false)
        let descriptor = open(temporaryPath, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o666)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        do {
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            do {
                try writeBytes(handle, data)
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            return try publish(temporaryPath, as: name, in: folder)
        } catch {
            unlink(temporaryPath)
            throw error
        }
    }

    /// Gives the file at `temporaryPath` the first free name from `name` in `folder`: a rename
    /// that fails when the name is taken, a symbolic link included. Where the volume has no such
    /// rename, a hard link to the name, which fails the same way, then the temporary name goes.
    private static func publish(_ temporaryPath: String, as name: String, in folder: URL) throws -> URL {
        let stem = (name as NSString).deletingPathExtension
        let suffix = (name as NSString).pathExtension
        for number in 1...10_000 {
            let base = number == 1 ? stem : "\(stem) \(number)"
            let file = folder.appending(path: suffix.isEmpty ? base : "\(base).\(suffix)", directoryHint: .notDirectory)
            let path = file.path(percentEncoded: false)
            if renamex_np(temporaryPath, path, UInt32(RENAME_EXCL)) == 0 { return file }
            if errno == EEXIST { continue }
            guard errno == ENOTSUP || errno == EINVAL else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            if link(temporaryPath, path) == 0 {
                unlink(temporaryPath)
                return file
            }
            if errno == EEXIST { continue }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        throw CocoaError(.fileWriteFileExists)
    }

    /// Adds a drop to the end of the queue and returns at once. Its run starts once every earlier
    /// drop's run has ended; it never cancels one. When the output folder of `options` cannot be
    /// found (#109), every file is skipped, and nothing is written in place instead.
    @discardableResult
    public func enqueue(_ urls: [URL], options: Options) -> Task<Result, Never> {
        queue.withLock { queue in
            let (previous, number) = (queue.last, queue.next)
            queue.next += 1
            let run = Task {
                await previous?.value
                defer { _ = self.queue.withLock { $0.runs.removeValue(forKey: number) } }
                return await self.run(urls, options: options)
            }
            queue.runs[number] = run
            queue.last = Task { _ = await run.value }
            return run
        }
    }

    /// Adds files the user sent, by a drop on the menu bar icon or the drop zone (#103, #104) or
    /// Shrink with Scrunch (#107), at the settings all of them use (`Options(settings:)`).
    /// `alwaysInPlace`: the files of a **Watched folder** (#108) are written in place, whatever
    /// Save shrunk files says.
    @discardableResult
    public func enqueue(_ urls: [URL], settings: Settings, alwaysInPlace: Bool = false) -> Task<Result, Never> {
        enqueue(urls, options: Options(settings: settings, alwaysInPlace: alwaysInPlace))
    }

    /// Adds files dropped on the menu bar icon or the drop zone (#103, #104), as
    /// `enqueue(_:settings:)` does, saved where `ShrunkFileDestination.ofDrop` says: with ⌘ held
    /// at the drop (#209), in the other destination. `outputFolder`: the folder the user last
    /// chose (`Settings.outputFolder`), nil when there is none. It is looked up here, at the drop:
    /// when it cannot be found (`OutputFolder.find`), ⌘ changes nothing for a setting in place.
    @discardableResult
    public func enqueue(_ urls: [URL], settings: Settings, commandHeld: Bool, outputFolder: Data?) -> Task<Result, Never> {
        var options = Options(settings: settings)
        let found = outputFolder.flatMap { OutputFolder.find($0, access: access) == nil ? nil : $0 }
        options.destination = .ofDrop(setting: options.destination, commandHeld: commandHeld, outputFolder: found)
        return enqueue(urls, options: options)
    }

    /// Adds new files of a **Watched folder** (#108), at its preset and output format (#144)
    /// (`Options(settings:watchedFolder:)`), written in place.
    @discardableResult
    public func enqueue(_ urls: [URL], settings: Settings, watchedFolder: WatchedFolder?) -> Task<Result, Never> {
        enqueue(urls, options: Options(settings: settings, watchedFolder: watchedFolder))
    }

    /// The capsule's Shrink anyway (#135): shrinks `pdf`, which a drop left as it is for its
    /// signature, at that drop's options, as any PDF shrinks: in place after a backup, or as a new
    /// file in the output folder, with Undo. Its signature becomes invalid. Added to the end of
    /// the queue, as a drop is.
    @discardableResult
    public func shrinkAnyway(_ pdf: SignedPDF) -> Task<Result, Never> {
        var options = pdf.options
        options.shrinkSignedPDFs = true
        return enqueue([pdf.file], options: options)
    }

    /// Adds files that came as open handles (#141) to the end of the queue, behind every drop,
    /// and returns at once. Each file is shrunk as a dropped file is, at the options' output
    /// format when the file `takesNewFormat` (#256), and written into its output; the run's
    /// outcomes come back one per file, in order. Settings' output folder does not apply: a
    /// handle has no folder. Cancel Shrinking does not stop it. Every file written shows in
    /// History, with no backup of the app's: the app cannot reach the file to restore it. A file
    /// the scrunch command backed up shows with that backup (`OpenFile.commandLine`).
    public func enqueue(_ files: [OpenFile], options: Options) -> Task<[ClipboardOutcome], Never> {
        enqueueLast { await self.run(files, options: options) }
    }

    /// Adds files that came as bytes from a Shortcuts action (#142) to the end of the queue,
    /// behind every drop, and returns at once. Images only: a sound (#139) is refused. Each image
    /// is shrunk as a dropped file is, at `options`, but nothing is written: each result comes
    /// back as a new file, so the file the bytes came from is never touched. With an output
    /// format, an image that would not come out in it (a GIF) is refused. With a `resize`, each
    /// image is resized only (`MaximumSizeLimit`), and comes back even when not smaller; one at
    /// or under the size, or that the engine does not resize, is refused. Settings' output folder
    /// does not apply. Cancel Shrinking does not stop it. Every new file shows in History, with
    /// no backup: there is nothing to restore.
    public func enqueue(_ files: [Data], options: Options) -> Task<[Returned], Never> {
        enqueueLast { await self.run(files, options: options) }
    }

    /// Runs `body` once every earlier run of the queue has ended, and returns its task at once.
    private func enqueueLast<T: Sendable>(_ body: @escaping @Sendable () async -> T) -> Task<T, Never> {
        queue.withLock { queue in
            let previous = queue.last
            let run = Task {
                await previous?.value
                return await body()
            }
            queue.last = Task { _ = await run.value }
            return run
        }
    }

    /// The user's Cancel (#172): the file in progress is not written, and no later file of its
    /// drop or of a queued drop is shrunk. Files already written stay written, with their
    /// backups. A file being written when it comes is written whole first; once this returns,
    /// nothing more is written. A drop after this runs as usual.
    public func cancel() {
        if writing.withLockIfAvailable({ _ in cancelRuns() }) == nil {
            cancelWaitsForAWrite()
            writing.withLock { _ in cancelRuns() }
        }
    }

    private func cancelRuns() {
        queue.withLock { $0.runs.values }.forEach { $0.cancel() }
    }

    private func run(_ urls: [URL], options: Options) async -> Result {
        // A Cancel that came first wins over a missing output folder.
        guard !Task.isCancelled else { return Result(outcome: .filesCancelled, userFileRuns: []) }
        var folder: OutputTarget?
        if case let .folder(bookmark) = options.destination {
            guard let found = OutputFolder.find(bookmark, access: access) else {
                return Result(outcome: .skipped(.outputFolderNotFound), userFileRuns: [])
            }
            folder = OutputTarget(url: found.url, bookmark: found.refreshedBookmark ?? bookmark)
        }
        let runID = HistoryStore.RunID()
        defer { history?.endRunLater(runID) }
        var runs: [HistoryStore.UserFileRun] = []
        var source: DownscaleSource?
        var videoSource: VideoSource?
        var pdfSource: PDFSource?
        let outcome = await CopiedFile.shrinkEach(urls, skipShrunkFiles: options.skipShrunkFiles) { index, data, type in
            let (outcome, run, capped) = await shrink(
                data, type, options: options, into: .userFile(urls[index], folder: folder), run: runID
            )
            if let run {
                runs.append(run)
                // Only the first file's original is kept: several files have nothing to downscale.
                // A GIF (#131) has none either: a downscale, crop, conversion or Fit under would
                // flatten it. Nor has a sound (#139), which is not an image.
                if runs.count == 1, type != .gif, !type.isAudio, case .replaced(_, _, _, nil, _) = outcome {
                    source = DownscaleSource(original: data, type: type, preset: options.quality, capped: capped)
                }
            }
            return outcome
        } video: { index, type in
            var facts: VideoFacts?
            // Held until the result is placed, not only while the helper works (#132).
            let handled = await self.keepAwake.run {
                await self.shrinkThroughHandles(
                    urls[index], type, options: options, into: folder, run: runID
                ) { input, output throws(EngineFailure) in
                    let outcome = try await self.engine.shrinkVideo(
                        input: input, output: output, type: type, quality: options.quality, metadata: options.metadata
                    )
                    facts = outcome.facts
                    return HandleOutcome(outcome)
                }
            }
            if let run = handled.userFileRun { runs.append(run) }
            if let facts {
                videoSource = self.videoSource(
                    for: urls[index], type, facts: facts, handled: handled, options: options, into: folder
                )
            }
            return handled.outcome
        } pdf: { index in
            let handled = await self.shrinkThroughHandles(
                urls[index], .pdf, options: options, into: folder, run: runID
            ) { input, output throws(EngineFailure) in
                HandleOutcome(try await self.engine.shrinkPDF(
                    input: input, output: output, quality: options.quality, metadata: options.metadata,
                    shrinkSigned: options.shrinkSignedPDFs
                ))
            }
            if let run = handled.userFileRun { runs.append(run) }
            pdfSource = self.pdfSource(for: urls[index], handled: handled, options: options, into: folder)
            return handled.outcome
        }
        // A cancelled run of files left the files as they were, not the clipboard (#175).
        var result = Result(
            outcome: outcome == .cancelled ? .filesCancelled : outcome, userFileRuns: runs,
            downscaleSource: runs.count == 1 ? source : nil, videoSource: urls.count == 1 ? videoSource : nil
        )
        if urls.count == 1 { result.pdfSource = pdfSource }
        // A signed PDF (#135): a watched folder skips it silently; a drop of it offers Shrink
        // anyway.
        if outcome == .skipped(.signedPDF) {
            if options.isWatchedFolder {
                result.showsCapsule = false
            } else if urls.count == 1 {
                result.signedPDF = SignedPDF(file: urls[0], options: options)
            }
        }
        return result
    }

    private func run(_ files: [OpenFile], options: Options) async -> [ClipboardOutcome] {
        let runID = HistoryStore.RunID()
        defer { history?.endRunLater(runID) }
        var outcomes: [ClipboardOutcome] = []
        for file in files {
            switch Self.read(file.input) {
            case let .skipped(reason):
                outcomes.append(.skipped(reason))
            case let .image(data, type):
                outcomes.append(await shrink(data, type, options: options, into: .open(file), run: runID).0)
            case .video, .pdf:
                // Video (#125) and PDF (#134) shrink only through their file's URL (a drop, the
                // Finder Service, watched folders, copied files), never from bytes.
                outcomes.append(.skipped(.unsupportedImage))
            }
        }
        return outcomes
    }

    private func run(_ files: [Data], options: Options) async -> [Returned] {
        let runID = HistoryStore.RunID()
        defer { history?.endRunLater(runID) }
        var returned: [Returned] = []
        for data in files {
            returned.append(await returning(data, options: options, run: runID))
        }
        return returned
    }

    /// What one file a Shortcuts action sent comes to (`enqueue(_:options:)`).
    private func returning(_ data: Data, options: Options, run runID: HistoryStore.RunID) async -> Returned {
        guard data.count <= CopiedFile.maximumSize else { return .unchanged(.skipped(.fileNotAvailable)) }
        guard let type = ImageType(signatureOf: data) else { return .unchanged(.skipped(.unsupportedImage)) }
        guard !type.isAudio, !type.isVideo, !type.isPDF else { return .refused(.notAnImage) }
        if let format = options.outputFormat.imageType, options.outputFormat.type(for: type) != format {
            return .refused(.notConvertible(to: format))
        }
        let bytes = ReturnedBytes()
        let outcome: ClipboardOutcome
        if let resize = options.resize {
            guard let limit = await MaximumSizeLimit.of(data, maximumSize: nil, resize: resize, engine: engine) else {
                return .refused(.withinSize)
            }
            let resized: DownscaledImage?
            do throws(EngineFailure) {
                resized = try await limit.downscale(
                    data, quality: options.quality, metadata: options.metadata, encoders: options.encoders, engine: engine
                )
            } catch {
                return .unchanged(error == .cancelled ? .cancelled : .failed(reason: error.reason))
            }
            guard let resized else { return .refused(.notResizable) }
            // Kept even when not smaller: the user asked for the size.
            outcome = save(
                resized.data, of: data, type, as: type, score: nil, hdr: nil, options: options, into: .returned(bytes),
                run: runID
            ).0
        } else {
            outcome = await shrink(data, type, options: options, into: .returned(bytes), run: runID).0
        }
        guard case let .replaced(_, _, _, _, formats) = outcome, let written = bytes.data.withLock({ $0 }) else {
            return .unchanged(outcome)
        }
        return .file(NewFile(data: written, type: formats?.to ?? type))
    }

    /// The bytes of an open file and their format, as `CopiedFile.read` reads a file: only a
    /// regular file, at most `CopiedFile.maximumSize`, in a format Scrunch reads. The **Shrunk
    /// mark** is the caller's to check: the sandbox does not let the app read an extended
    /// attribute through a handle.
    private static func read(_ handle: FileHandle) -> CopiedFile.Read {
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
            info.st_size <= CopiedFile.maximumSize
        else { return .skipped(.fileNotAvailable) }
        guard (try? handle.seek(toOffset: 0)) != nil,
            let head = try? handle.read(upToCount: CopiedFile.signatureLength) ?? Data()
        else { return .skipped(.fileNotAvailable) }
        // A video (#125) or a PDF (#134) is shrunk only through its file's URL, never from bytes:
        // only its first bytes are read.
        if let type = ImageType(signatureOf: head), type.isVideo || type.isPDF { return .skipped(.unsupportedImage) }
        guard let rest = try? handle.readToEnd() ?? Data() else { return .skipped(.fileNotAvailable) }
        let data = head + rest
        guard let type = ImageType(signatureOf: data), !type.isVideo, !type.isPDF else {
            return .skipped(.unsupportedImage)
        }
        return .image(data, type)
    }

    /// Writes `data` into `file`'s output, a new, empty file, whole: a write that stops short
    /// throws, so the caller never takes part of a result for it. The sandbox does not let the app
    /// set an extended attribute or a date through a handle: the **Shrunk mark** is the caller's
    /// to write, and "Keep file dates and tags" does not apply. `pwrite`: a test's seam for a short
    /// write.
    static func write(
        _ data: Data, into file: OpenFile,
        pwrite: (Int32, UnsafeRawPointer?, Int, off_t) -> Int = { Darwin.pwrite($0, $1, $2, $3) }
    ) throws {
        let descriptor = file.output.fileDescriptor
        let written = data.withUnsafeBytes { pwrite(descriptor, $0.baseAddress, $0.count, 0) }
        guard written == data.count else { throw CocoaError(.fileWriteUnknown) }
    }

    /// What Convert to GIF (#126) converts, and Remove audio (#127), the minus button and Crop
    /// (#129) write again, for `file`, a video the run shrank or left as it is (`handled`), when
    /// the capsule offers any of them (`VideoSource.Offers`); nil otherwise. The original is
    /// the backup's copy when the run wrote over the file, and the file itself, never changed,
    /// when the run wrote into the output folder or left the file as it is.
    private func videoSource(
        for file: URL, _ type: ImageType, facts: VideoFacts, handled: HandleRun, options: Options,
        into folder: OutputTarget?
    ) -> VideoSource? {
        let offers = VideoSource.Offers(facts: facts, outcome: handled.outcome)
        guard offers.any else { return nil }
        let (preset, metadata) = (options.quality, options.metadata)
        switch handled.outcome {
        case let .replaced(before, _, _, _, _):
            guard let run = handled.userFileRun,
                  let original = folder == nil ? backups.originalCopyURL(of: run.backup) : file
            else { return nil }
            return VideoSource(
                original: original, type: type, originalSize: before, preset: preset, metadata: metadata, facts: facts,
                offers: offers, destination: .result(backup: run.backup, historyEntry: handled.historyEntry)
            )
        case let .unchanged(size, _):
            return VideoSource(
                original: file, type: type, originalSize: size, preset: preset, metadata: metadata, facts: facts,
                offers: offers, destination: .original(UnchangedFilePlacement(shrinker: self, file: file, folder: folder))
            )
        default:
            return nil
        }
    }

    /// What Fit under (#136) fits for `file`, a PDF the run shrank or left as it is, already
    /// optimal (`handled`): the original is the backup's copy when the run wrote over the file,
    /// and the file itself, never changed, when the run wrote into the output folder or left the
    /// file as it is. Nil for a PDF the run skipped or left for another reason, which no step
    /// would change.
    private func pdfSource(
        for file: URL, handled: HandleRun, options: Options, into folder: OutputTarget?
    ) -> PDFSource? {
        let (preset, metadata, shrinkSigned) = (options.quality, options.metadata, options.shrinkSignedPDFs)
        switch handled.outcome {
        case let .replaced(before, after, _, _, _):
            guard let run = handled.userFileRun,
                  let original = folder == nil ? backups.originalCopyURL(of: run.backup) : file
            else { return nil }
            return PDFSource(
                original: original, originalSize: before, resultSize: after, preset: preset, metadata: metadata,
                shrinkSigned: shrinkSigned, destination: .result(backup: run.backup, historyEntry: handled.historyEntry)
            )
        case let .unchanged(size, .alreadyOptimal):
            return PDFSource(
                original: file, originalSize: size, resultSize: size, preset: preset, metadata: metadata,
                shrinkSigned: shrinkSigned,
                destination: .original(UnchangedFilePlacement(shrinker: self, file: file, folder: folder))
            )
        default:
            return nil
        }
    }

    /// Where Convert to GIF (#126) saves the GIF of a video the run left as it is: as a file in
    /// another format is (#159), beside `file` with the original in a backup, or as a new file in
    /// the output `folder`. Remove audio (#127) writes its video as a shrunk video is written, and
    /// Fit under (#136) its PDF as a shrunk PDF is.
    struct UnchangedFilePlacement: Equatable, Sendable {
        /// What `placeFirst` wrote: its user file run, for Undo, and History's entry.
        struct Placed {
            let run: HistoryStore.UserFileRun
            let historyEntry: HistoryEntry.ID?
            /// The original after the write: `original` as it was in the output folder, where the
            /// file was never changed; in place, the backup's copy, nil when the backup has none.
            let original: URL?
        }
        let shrinker: DroppedFileShrinker
        let file: URL
        let folder: OutputTarget?

        /// Writes `data`, in `type`, for the file, and returns its backup. Throws
        /// `BackupStore.Failure.convertedFileNotWritten` when something has the new file's name.
        func place(_ data: Data, as type: ImageType, keepFileAttributes: Bool) throws -> BackupStore.ID {
            try shrinker.writing.withLock { _ in
                let placement = Placement.userFile(file, folder: folder)
                let name = type.renaming(file.lastPathComponent)
                guard let backup = try shrinker.place(data, named: name, into: placement, keepFileAttributes: keepFileAttributes)
                else { throw BackupStore.Failure.couldNotWrite }
                return backup
            }
        }

        /// Writes the video at `result` for the file, over it after a backup or as a new file in
        /// the output folder, as a shrunk video is written (`placeFile`), and returns its backup.
        func placeFile(_ result: URL, keepFileAttributes: Bool) throws -> BackupStore.ID {
            try shrinker.writing.withLock { _ in
                try shrinker.placeFile(result, for: file, into: folder, keepFileAttributes: keepFileAttributes)
            }
        }

        /// Writes `result`, `size` bytes in `type`, for the file as `placeFile` does, the first
        /// write for a file the run left as it is, and History records it as `preset`'s run from
        /// the original's `originalSize`. Returns what it wrote; after it, the next write goes over
        /// the written file (`BackupStore.rewrite`), from `Placed.original`. Throws when nothing
        /// is written.
        func placeFirst(
            _ result: URL, size: Int, type: ImageType, originalSize: Int, preset: QualityPreset, original: URL,
            backups: BackupStore, history: HistoryStore?, keepFileAttributes: Bool
        ) throws -> Placed {
            let backup = try placeFile(result, keepFileAttributes: keepFileAttributes)
            let entry = history?.recordSizesLater(
                originalSize: originalSize, type: type, optimizedSize: size, preset: preset, backup: backup
            )
            return Placed(
                run: HistoryStore.UserFileRun(backup: backup, originalType: type), historyEntry: entry,
                // In place, the file now holds the result; its original is in the backup.
                original: folder == nil ? backups.originalCopyURL(of: backup) : original
            )
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.shrinker === rhs.shrinker && lhs.file == rhs.file && lhs.folder == rhs.folder
        }
    }

    /// The output folder a run writes in (#109), and its bookmark, for Restore to delete a copy.
    struct OutputTarget: Equatable {
        let url: URL
        let bookmark: Data
    }

    /// Where a run writes a shrunk file: over a **User file** or into the output `folder`, into
    /// an open file's output (#141), or nowhere, kept for a Shortcuts action to return (#142).
    private enum Placement {
        case userFile(URL, folder: OutputTarget?)
        case open(OpenFile)
        case returned(ReturnedBytes)
    }

    /// The result a run keeps for a Shortcuts action (#142).
    private final class ReturnedBytes: Sendable {
        let data = Mutex<Data?>(nil)
    }

    /// Writes `best` for `file`: over it after a backup, or, with a `folder`, as a new file there,
    /// recorded so Restore deletes it. With `keepFileAttributes` (#110), the new file gets the
    /// original's Finder **Tags**, creation date and modification date; its Date Added stays its
    /// own, the day it came in the folder. With a `name` (#159), `best` is in another format: in
    /// place it goes beside `file` under that name, and `file` goes to the backup and is removed;
    /// in the folder it goes under that name. Returns the backup. An open file (#141) has none.
    private func place(
        _ best: Data, named name: String?, into placement: Placement, keepFileAttributes: Bool
    ) throws -> BackupStore.ID? {
        let file: URL
        let folder: OutputTarget?
        switch placement {
        case let .open(open):
            try Self.write(best, into: open)
            return nil
        case let .returned(bytes):
            bytes.data.withLock { $0 = best }
            return nil
        case let .userFile(url, target):
            file = url
            folder = target
        }
        guard let folder else {
            if let name { return try backups.backUp(file, replacingWith: best, named: name, keepFileAttributes: keepFileAttributes) }
            return try backups.backUp(file, keepFileAttributes: keepFileAttributes) { try write(best, $0) }
        }
        return try placeNew(for: file, named: name, in: folder, keepFileAttributes: keepFileAttributes) {
            try Self.writeNew(best, named: $0, in: $1)
        }
    }

    /// Writes a shrunk video (#125) or PDF (#134), the file at `result`, for `file` as `place`
    /// writes an image's bytes: over it after a backup, or as a new file in `folder`. The bytes
    /// are copied from file to file, never all in memory.
    private func placeFile(
        _ result: URL, for file: URL, into folder: OutputTarget?, keepFileAttributes: Bool
    ) throws -> BackupStore.ID {
        guard let folder else {
            return try backups.backUp(file, keepFileAttributes: keepFileAttributes) { target in
                let handle = try FileHandle(forWritingTo: target)
                defer { try? handle.close() }
                try handle.truncate(atOffset: 0)
                try Self.copy(result, into: handle)
            }
        }
        return try placeNew(for: file, named: nil, in: folder, keepFileAttributes: keepFileAttributes) {
            try Self.writeNew(Data(), named: $0, in: $1) { handle, _ in try Self.copy(result, into: handle) }
        }
    }

    /// Appends the bytes of the file at `source` to `handle`.
    static func copy(_ source: URL, into handle: FileHandle) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        while let chunk = try input.read(upToCount: 4 << 20), !chunk.isEmpty {
            try handle.write(contentsOf: chunk)
        }
    }

    /// `place` into the output folder: `writeNew` writes the new file under the name it gets,
    /// in the folder it gets, and returns it; it is recorded so Restore deletes it.
    private func placeNew(
        for file: URL, named name: String?, in folder: OutputTarget, keepFileAttributes: Bool,
        writeNew: (String, URL) throws -> URL
    ) throws -> BackupStore.ID {
        var attributes = keepFileAttributes ? FileAttributes.capture(file) : nil
        attributes?.dateAdded = nil
        return try access.withAccess(to: folder.url) {
            let copy = try writeNew(name ?? file.lastPathComponent, folder.url)
            // Before the record, so its fingerprint is of the file as Scrunch left it.
            attributes?.apply(to: copy)
            do {
                return try backups.recordCopy(copy, in: folder.bookmark)
            } catch {
                try? FileManager.default.removeItem(at: copy)
                throw error
            }
        }
    }

    /// Shrinks one file in the two tiers a copied file gets (`ShrinkTiers`). The smallest result
    /// smaller than the original is written, once. An HDR image whose only change is blanked
    /// metadata is not written, as over several copied files (#73); one that gets smaller and
    /// stays HDR is (#171). A file over Maximum size (#119) is capped in the final tier, with no
    /// first tier (`MaximumSizeLimit`), and written even when not smaller, except into an open file
    /// (#141) or a Shortcuts action's result (#142); `capped` is the written result when it is the
    /// capped image.
    private func shrink(
        _ input: Data, _ type: ImageType, options: Options, into placement: Placement, run runID: HistoryStore.RunID
    ) async -> (ClipboardOutcome, HistoryStore.UserFileRun?, capped: Data?) {
        // A sound (#139) has no size in pixels: Maximum size does not apply to it.
        let limit = type.isAudio ? nil : await MaximumSizeLimit.of(input, maximumSize: options.maximumSize, engine: engine)
        let target = options.outputFormat.type(for: type)
        if target != type {
            return await convert(input, from: type, to: target, limit: limit, options: options, into: placement, run: runID)
        }
        let (quality, metadata) = (options.quality, options.metadata)
        // The smallest result so far, and the engine's score of it for Compare (#153).
        var best: (data: Data, score: Double?)?
        if limit == nil, ShrinkTiers.runsFast(type, metadata: metadata),
            case let .changed(fast, _, score) = await ShrinkTiers.outcome(of: { () async throws(EngineFailure) in
                try await engine.optimizeFast(input, metadata: metadata, encoders: options.encoders)
            }),
            fast.count < input.count {
            best = (fast, score)
        }
        let fullSearch = { () async throws(EngineFailure) -> OptimizeOutcome in
            try await self.engine.optimize(
                input, quality: quality, metadata: metadata, budget: nil, encoders: options.encoders
            )
        }
        let (final, capped) = if let limit {
            await limit.finalTier(
                input, quality: quality, metadata: metadata, encoders: options.encoders, engine: engine,
                otherwise: fullSearch
            )
        } else {
            (await ShrinkTiers.outcome(of: fullSearch), false)
        }
        var hdr: HistoryEntry.HDR?
        // The capped image is written even when it is not smaller: the limit comes first. Not into
        // an open file (#141), which has no backup to put the original back from.
        let capFirst: Bool
        if case .userFile = placement { capFirst = capped } else { capFirst = false }
        switch final {
        case let .changed(optimized, _, score) where capFirst || optimized.count < (best?.data.count ?? input.count):
            best = (optimized, score)
        case let .hdrShrunk(optimized, score) where optimized.count < (best?.data.count ?? input.count):
            best = (optimized, score)
            hdr = .kept
        default: break
        }
        // Cancelled: nothing is written, not even a smaller fast result (#172).
        if Task.isCancelled { return (.cancelled, nil, nil) }
        guard let best else {
            switch final {
            case .cancelled: return (.cancelled, nil, nil)
            case let .failed(reason): return (.failed(reason: reason), nil, nil)
            case let .unchanged(reason): return (.unchanged(size: input.count, reason: reason), nil, nil)
            case .hdrMetadataRemoved, .hdrShrunk, .hdrFlattened: return (.unchanged(size: input.count, reason: .hdr), nil, nil)
            case .changed: return (.unchanged(size: input.count, reason: .alreadyOptimal), nil, nil)
            }
        }
        let (outcome, run) = save(
            best.data, of: input, type, as: type, score: best.score, hdr: hdr, options: options, into: placement, run: runID
        )
        return (outcome, run, capped ? best.data : nil)
    }

    /// What `shrinkThroughHandles` did with one file: its outcome, and, when it wrote the file,
    /// the user file run for Undo and the History entry.
    private struct HandleRun {
        var outcome: ClipboardOutcome
        var userFileRun: HistoryStore.UserFileRun?
        var historyEntry: HistoryEntry.ID?

        init(_ outcome: ClipboardOutcome, _ userFileRun: HistoryStore.UserFileRun? = nil, entry: HistoryEntry.ID? = nil) {
            self.outcome = outcome
            self.userFileRun = userFileRun
            historyEntry = entry
        }
    }

    /// What the helper did with a file it shrinks through file handles: wrote a result of `size`
    /// bytes, or left the file as it is, for a reason a shrink could not change (`unchanged`) or
    /// one the user can (`skipped`, a signed PDF, #135).
    private enum HandleOutcome {
        case shrunk(size: Int)
        case unchanged(UnchangedReason)
        case skipped(SkipReason)

        init(_ outcome: VideoOutcome) {
            switch outcome {
            case let .shrunk(result): self = .shrunk(size: result.size)
            case let .unchanged(reason, _): self = .unchanged(reason)
            }
        }

        init(_ outcome: PDFOutcome) {
            switch outcome {
            case let .shrunk(size): self = .shrunk(size: size)
            case let .unchanged(reason): self = .unchanged(reason)
            case .signed: self = .skipped(.signedPDF)
            }
        }
    }

    /// Shrinks one MP4 or MOV (#125), or one PDF (#134), of `type`: `shrink` has the helper read
    /// it through a file handle and write the result into a temporary file through another, so
    /// none of its bytes go to the helper and none are held in memory. It is opened as an image
    /// file is: never through a symbolic link, and only a regular file. The result is written for
    /// `file` (`placeFile`) only when it is smaller, as the same type: the output format (#159)
    /// and Maximum size (#119) are for images. History records its sizes.
    private func shrinkThroughHandles(
        _ file: URL, _ type: ImageType, options: Options, into folder: OutputTarget?, run runID: HistoryStore.RunID,
        shrink: (_ input: FileHandle, _ output: FileHandle) async throws(EngineFailure) -> HandleOutcome
    ) async -> HandleRun {
        let temporary = FileManager.default.temporaryDirectory
            .appending(path: "scrunch-\(UUID().uuidString).\(type.fileExtension)", directoryHint: .notDirectory)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let opened = CopiedFile.openRegularFile(file) else { return HandleRun(.skipped(.fileNotAvailable)) }
        let input = opened.handle
        let output: FileHandle
        do {
            guard FileManager.default.createFile(atPath: temporary.path(percentEncoded: false), contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            output = try FileHandle(forUpdating: temporary)
        } catch {
            return HandleRun(.skipped(.fileNotAvailable))
        }
        let originalSize = Int(opened.info.st_size)
        let outcome: HandleOutcome
        do throws(EngineFailure) {
            defer {
                try? input.close()
                try? output.close()
            }
            outcome = try await shrink(input, output)
        } catch {
            return HandleRun(error == .cancelled || Task.isCancelled ? .cancelled : .failed(reason: error.reason))
        }
        if Task.isCancelled { return HandleRun(.cancelled) }
        let reported: Int
        switch outcome {
        case let .shrunk(size): reported = size
        case let .unchanged(reason): return HandleRun(.unchanged(size: originalSize, reason: reason))
        case let .skipped(reason):
            // A watched folder's skip shows no capsule: History keeps it (#135).
            if options.isWatchedFolder, reason == .signedPDF {
                history?.recordSkipLater(size: originalSize, type: type, preset: options.quality, skip: .signedPDF, run: runID)
            }
            return HandleRun(.skipped(reason))
        }
        // Never a larger file, whatever the helper says: the size on disk decides.
        let size = (try? temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? nil
        guard let size, size == reported, size < originalSize else {
            return HandleRun(.unchanged(size: originalSize, reason: .alreadyOptimal))
        }
        let written = writing.withLock { _ -> Swift.Result<BackupStore.ID, any Error>? in
            guard !Task.isCancelled else { return nil }
            return Swift.Result {
                try placeFile(temporary, for: file, into: folder, keepFileAttributes: options.keepFileAttributes)
            }
        }
        let backup: BackupStore.ID
        switch written {
        case nil: return HandleRun(.cancelled)
        case let .success(id)?: backup = id
        case .failure?: return HandleRun(.failed(reason: "could not write the file"))
        }
        let entry = history?.recordSizesLater(
            originalSize: originalSize, type: type, optimizedSize: size, preset: options.quality, backup: backup, run: runID
        )
        // No History entry in the outcome: the capsule offers no Compare for a video or a PDF.
        // It comes back on its own, for Convert to GIF (#126).
        return HandleRun(
            .replaced(before: originalSize, after: size), HistoryStore.UserFileRun(backup: backup, originalType: type),
            entry: entry
        )
    }

    /// Shrinks one file into `target`, another format (#159), with the engine's conversion at the
    /// preset, in the final tier only and with no budget, as a shrink's final search (ADR-0002).
    /// The result is written only when smaller. A JPEG of an image with transparency is never
    /// made: the file is skipped, not flattened. At Lossless, nor is a JPEG or AVIF, which the
    /// engine encodes lossy even then: the file is skipped, not written lossy. A file over Maximum
    /// size (#119) is capped at the highest quality first (`MaximumSizeLimit.atHighestQuality`),
    /// then converted, and written even when it is not smaller; that capped image comes back with
    /// the outcome, for the capsule's controls to start from (#122).
    private func convert(
        _ input: Data, from type: ImageType, to target: ImageType, limit: MaximumSizeLimit?, options: Options,
        into placement: Placement, run runID: HistoryStore.RunID
    ) async -> (ClipboardOutcome, HistoryStore.UserFileRun?, capped: Data?) {
        if let refusal = target.conversionRefusal(at: options.quality) { return (.skipped(refusal), nil, nil) }
        let converted: Data
        var capped: Data?
        do throws(EngineFailure) {
            // Over Maximum size (#119), the image capped at the highest quality is what is
            // converted: a PNG capped without loss, a JPEG re-encoded at the highest quality.
            capped = try await limit?.atHighestQuality(
                input, metadata: options.metadata, encoders: options.encoders, engine: engine
            )
            converted = try await engine.convert(
                capped ?? input, to: target, quality: options.quality, metadata: options.metadata, budget: nil,
                encoders: options.encoders
            )
        } catch {
            switch await ConversionFailure.of(error, converting: input, to: target, engine: engine) {
            case .cancelled: return (.cancelled, nil, nil)
            case let .unchanged(reason): return (.unchanged(size: input.count, reason: reason), nil, nil)
            case let .refused(reason): return (.skipped(reason), nil, nil)
            case let .failed(error): return (.failed(reason: error.reason), nil, nil)
            }
        }
        if Task.isCancelled { return (.cancelled, nil, nil) }
        // The capped image is written even when it is not smaller: the limit comes first. So is a
        // file Convert Files converts (#142): the user picked the format.
        guard capped != nil || options.keepsLargerConversion || converted.count < input.count else {
            return (.unchanged(size: input.count, reason: .alreadyOptimal), nil, nil)
        }
        let (outcome, run) = save(
            converted, of: input, type, as: target, score: nil, hdr: nil, options: options, into: placement, run: runID
        )
        return (outcome, run, capped)
    }

    /// Writes `best`, the shrunk `input` in `target`, where `placement` says (`place`), unless
    /// Cancel came first, and records it in History with `score`, the engine's score of `best`
    /// (#153).
    private func save(
        _ best: Data, of input: Data, _ type: ImageType, as target: ImageType, score: Double?, hdr: HistoryEntry.HDR?,
        options: Options, into placement: Placement, run runID: HistoryStore.RunID
    ) -> (ClipboardOutcome, HistoryStore.UserFileRun?) {
        var name: String?
        if target != type {
            switch placement {
            case let .userFile(file, _):
                name = target.renaming(file.lastPathComponent)
            // A Shortcuts action (#142) names its new file itself.
            case .returned: break
            // The scrunch command names the new file from the result's format (#256); any other
            // caller keeps the file's own.
            case let .open(file): if !file.takesNewFormat { return (.skipped(.convertedFileNotWritten), nil) }
            }
        }
        let written = writing.withLock { _ -> Swift.Result<BackupStore.ID?, any Error>? in
            guard !Task.isCancelled else { return nil }
            return Swift.Result {
                try place(best, named: name, into: placement, keepFileAttributes: options.keepFileAttributes)
            }
        }
        let backup: BackupStore.ID?
        switch written {
        case nil: return (.cancelled, nil)
        case let .success(id)?: backup = id
        case .failure(BackupStore.Failure.convertedFileNotWritten)?: return (.skipped(.convertedFileNotWritten), nil)
        case .failure?: return (.failed(reason: "could not write the file"), nil)
        }
        var commandLine: HistoryEntry.CommandLineBackup?
        if case let .open(file) = placement { commandLine = file.commandLine }
        let entry = history?.recordLater(
            original: input, originalType: type, optimized: best, optimizedType: target, preset: options.quality,
            score: score, hdr: hdr, backup: backup, run: runID, commandLine: commandLine
        )
        let formats = FormatChange(from: type, to: target)
        return (
            .replaced(before: input.count, after: best.count, historyEntry: entry, hdr: hdr, formats: formats),
            backup.map { HistoryStore.UserFileRun(backup: $0, originalType: type) }
        )
    }
}
