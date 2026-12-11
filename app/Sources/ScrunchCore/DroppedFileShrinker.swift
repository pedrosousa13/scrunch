import Foundation
import ScrunchDecoderProtocol
import Synchronization

/// Shrinks the files dropped on the menu bar icon, in place (#103). Each dropped item gets the
/// same decision as a copied file (`CopiedFile`, `ClipboardPolicy.decideCopiedFiles`): each
/// PNG or JPEG shrinks, every other item is skipped. A shrunk file is written over in the same
/// file (same inode), only when it got smaller, after its original is saved in the backup
/// store. Drops run one after another, in the order they came, each file in drop order with its
/// own full search; there is no cap on the number of files. With an output format (#159), a file
/// is saved in that format under its extension instead: beside its original, which goes to the
/// backup store and is removed, or in the output folder.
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
    }

    /// The settings one drop runs with, read when it comes.
    public struct Options: Sendable {
        public var quality: QualityPreset
        public var metadata: MetadataPolicy
        /// "Shrink HDR images" (#171): when off, an HDR image is not written, as before #171.
        public var shrinkHDR: Bool
        /// "Pure-Rust PNG compression" (#183), for every engine request of the drop.
        public var pureRustPNG: Bool
        /// "Own PNG quantizer" (#184), for the drop's final searches.
        public var ownPNGQuantizer: Bool
        /// "Pure-Rust JPEG encoder" (#186), for the drop's final searches.
        public var pureRustJPEG: Bool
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
        /// "Pure-Rust WebP encoder" (#185), for a file saved as WebP (#159).
        public var pureRustWebP: Bool
        /// Maximum size (#119): a file over it is capped (`MaximumSizeLimit`). Nil, Off: every
        /// request is as before.
        public var maximumSize: MaximumSize?

        public init(
            quality: QualityPreset, metadata: MetadataPolicy, shrinkHDR: Bool, pureRustPNG: Bool, ownPNGQuantizer: Bool,
            pureRustJPEG: Bool, keepFileAttributes: Bool, destination: ShrunkFileDestination, skipShrunkFiles: Bool = true,
            outputFormat: OutputFormat = .sameAsOriginal, pureRustWebP: Bool = false, maximumSize: MaximumSize? = nil
        ) {
            self.quality = quality
            self.metadata = metadata
            self.shrinkHDR = shrinkHDR
            self.pureRustPNG = pureRustPNG
            self.ownPNGQuantizer = ownPNGQuantizer
            self.pureRustJPEG = pureRustJPEG
            self.keepFileAttributes = keepFileAttributes
            self.destination = destination
            self.skipShrunkFiles = skipShrunkFiles
            self.outputFormat = outputFormat
            self.pureRustWebP = pureRustWebP
            self.maximumSize = maximumSize
        }
    }

    private let engine: any Engine
    private let backups: BackupStore
    private let access: any BackupFileAccess
    private let history: HistoryStore?
    private let write: @Sendable (Data, URL) throws -> Void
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
    public convenience init(
        engine: any Engine, backups: BackupStore, history: HistoryStore? = nil,
        write: @escaping @Sendable (Data, URL) throws -> Void = DroppedFileShrinker.writeInPlace,
        access: any BackupFileAccess = SecurityScopedFileAccess()
    ) {
        self.init(engine: engine, backups: backups, history: history, write: write, access: access, cancelWaitsForAWrite: {})
    }

    init(
        engine: any Engine, backups: BackupStore, history: HistoryStore?,
        write: @escaping @Sendable (Data, URL) throws -> Void, access: any BackupFileAccess,
        cancelWaitsForAWrite: @escaping @Sendable () -> Void
    ) {
        self.engine = engine
        self.backups = backups
        self.access = access
        self.history = history
        self.write = write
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
    /// Shrink with Scrunch (#107), at the settings all of them use: Settings' preset, metadata
    /// policy, "Shrink HDR images", "Pure-Rust PNG compression", "Own PNG quantizer", "Pure-Rust
    /// JPEG encoder", "Keep file dates and tags", Save shrunk files, "Skip files Scrunch already
    /// shrank", the preset's output format (#159), "Pure-Rust WebP encoder" and Maximum size
    /// (#119), read now. The one place that makes `Options` from Settings, so every source stays
    /// the same. `alwaysInPlace`: the files of a **Watched folder** (#108) are written in place,
    /// whatever Save shrunk files says.
    @discardableResult
    public func enqueue(_ urls: [URL], settings: Settings, alwaysInPlace: Bool = false) -> Task<Result, Never> {
        let encoders = settings.encoderSwitches()
        return enqueue(urls, options: Options(
            quality: settings.quality, metadata: settings.metadata, shrinkHDR: settings.shrinkHDRImages,
            pureRustPNG: encoders.pureRustPNG, ownPNGQuantizer: encoders.ownPNGQuantizer,
            pureRustJPEG: encoders.pureRustJPEG, keepFileAttributes: settings.keepFileDatesAndTags,
            destination: alwaysInPlace ? .inPlace : settings.destination, skipShrunkFiles: settings.skipShrunkFiles,
            outputFormat: settings.outputFormat(for: settings.quality), pureRustWebP: encoders.pureRustWebP,
            maximumSize: settings.maximumSize
        ))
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
        let outcome = await CopiedFile.shrinkEach(urls, skipShrunkFiles: options.skipShrunkFiles) { index, data, type in
            let (outcome, run, capped) = await shrink(
                urls[index], data, type, options: options, into: folder, run: runID
            )
            if let run {
                runs.append(run)
                // Only the first file's original is kept: several files have nothing to downscale.
                // A GIF (#131) has none either: a downscale, crop, conversion or Fit under would
                // flatten it.
                if runs.count == 1, type != .gif, case .replaced(_, _, _, nil, _) = outcome {
                    source = DownscaleSource(original: data, type: type, preset: options.quality, capped: capped)
                }
            }
            return outcome
        } video: { index, type in
            let (outcome, run) = await self.shrinkVideo(urls[index], type, options: options, into: folder, run: runID)
            if let run { runs.append(run) }
            return outcome
        }
        // A cancelled run of files left the files as they were, not the clipboard (#175).
        return Result(
            outcome: outcome == .cancelled ? .filesCancelled : outcome, userFileRuns: runs,
            downscaleSource: runs.count == 1 ? source : nil
        )
    }

    /// The output folder a run writes in (#109), and its bookmark, for Restore to delete a copy.
    private struct OutputTarget {
        let url: URL
        let bookmark: Data
    }

    /// Writes `best` for `file`: over it after a backup, or, with a `folder`, as a new file there,
    /// recorded so Restore deletes it. With `keepFileAttributes` (#110), the new file gets the
    /// original's Finder **Tags**, creation date and modification date; its Date Added stays its
    /// own, the day it came in the folder. With a `name` (#159), `best` is in another format: in
    /// place it goes beside `file` under that name, and `file` goes to the backup and is removed;
    /// in the folder it goes under that name. Returns the backup.
    private func place(
        _ best: Data, for file: URL, named name: String?, into folder: OutputTarget?, keepFileAttributes: Bool
    ) throws -> BackupStore.ID {
        guard let folder else {
            if let name { return try backups.backUp(file, replacingWith: best, named: name, keepFileAttributes: keepFileAttributes) }
            return try backups.backUp(file, keepFileAttributes: keepFileAttributes) { try write(best, $0) }
        }
        return try placeNew(for: file, named: name, in: folder, keepFileAttributes: keepFileAttributes) {
            try Self.writeNew(best, named: $0, in: $1)
        }
    }

    /// Writes a shrunk video (#125), the file at `result`, for `file` as `place` writes an
    /// image's bytes: over it after a backup, or as a new file in `folder`. The bytes are copied
    /// from file to file, never all in memory.
    private func placeVideo(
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
    private static func copy(_ source: URL, into handle: FileHandle) throws {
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
    /// first tier (`MaximumSizeLimit`); `capped` is the written result when it is the capped image.
    private func shrink(
        _ file: URL, _ input: Data, _ type: ImageType, options: Options, into folder: OutputTarget?,
        run runID: HistoryStore.RunID
    ) async -> (ClipboardOutcome, HistoryStore.UserFileRun?, capped: Data?) {
        let limit = await MaximumSizeLimit.of(input, maximumSize: options.maximumSize, engine: engine)
        let target = options.outputFormat.type(for: type)
        if target != type {
            return await convert(file, input, from: type, to: target, limit: limit, options: options, into: folder, run: runID)
        }
        let (quality, metadata) = (options.quality, options.metadata)
        // The smallest result so far, and the engine's score of it for Compare (#153).
        var best: (data: Data, score: Double?)?
        if limit == nil, ShrinkTiers.runsFast(type, metadata: metadata),
            case let .changed(fast, _, score) = await ShrinkTiers.outcome(of: { () async throws(EngineFailure) in
                try await engine.optimizeFast(input, metadata: metadata, pureRustPNG: options.pureRustPNG)
            }),
            fast.count < input.count {
            best = (fast, score)
        }
        let fullSearch = { () async throws(EngineFailure) -> OptimizeOutcome in
            try await self.engine.optimize(
                input, quality: quality, metadata: metadata, budget: nil, shrinkHDR: options.shrinkHDR,
                pureRustPNG: options.pureRustPNG, ownPNGQuantizer: options.ownPNGQuantizer,
                pureRustJPEG: options.pureRustJPEG
            )
        }
        let (final, capped) = if let limit {
            await limit.finalTier(
                input, quality: quality, metadata: metadata, pureRustPNG: options.pureRustPNG,
                ownPNGQuantizer: options.ownPNGQuantizer, pureRustJPEG: options.pureRustJPEG, engine: engine,
                otherwise: fullSearch
            )
        } else {
            (await ShrinkTiers.outcome(of: fullSearch), false)
        }
        var hdr: HistoryEntry.HDR?
        switch final {
        // The capped image is written even when it is not smaller: the limit comes first.
        case let .changed(optimized, _, score) where capped || optimized.count < (best?.data.count ?? input.count):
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
            best.data, of: input, type, as: type, for: file, score: best.score, hdr: hdr, options: options, into: folder,
            run: runID
        )
        return (outcome, run, capped ? best.data : nil)
    }

    /// Shrinks one MP4 or MOV (#125): the helper reads it through a file handle and writes the
    /// result into a temporary file through another, so no video bytes go to the helper and none
    /// are held in memory. The result is written for `file` (`placeVideo`) only when it is
    /// smaller, in the same container: the output format (#159) and Maximum size (#119) are for
    /// images. History records its sizes.
    private func shrinkVideo(
        _ file: URL, _ type: ImageType, options: Options, into folder: OutputTarget?, run runID: HistoryStore.RunID
    ) async -> (ClipboardOutcome, HistoryStore.UserFileRun?) {
        let temporary = FileManager.default.temporaryDirectory
            .appending(path: "scrunch-video-\(UUID().uuidString).\(type.fileExtension)", directoryHint: .notDirectory)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let input: FileHandle
        let output: FileHandle
        do {
            input = try FileHandle(forReadingFrom: file)
            guard FileManager.default.createFile(atPath: temporary.path(percentEncoded: false), contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            output = try FileHandle(forWritingTo: temporary)
        } catch {
            return (.skipped(.fileNotAvailable), nil)
        }
        var info = stat()
        let originalSize = fstat(input.fileDescriptor, &info) == 0 ? Int(info.st_size) : 0
        let outcome: VideoOutcome
        do throws(EngineFailure) {
            defer {
                try? input.close()
                try? output.close()
            }
            outcome = try await engine.shrinkVideo(
                input: input, output: output, type: type, quality: options.quality, metadata: options.metadata
            )
        } catch {
            return (error == .cancelled || Task.isCancelled ? .cancelled : .failed(reason: error.reason), nil)
        }
        if Task.isCancelled { return (.cancelled, nil) }
        let result: VideoResult
        switch outcome {
        case let .shrunk(shrunk): result = shrunk
        case let .unchanged(reason): return (.unchanged(size: originalSize, reason: reason), nil)
        }
        // Never a larger file, whatever the helper says: the size on disk decides.
        let size = (try? temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? nil
        guard let size, size == result.size, size < originalSize else {
            return (.unchanged(size: originalSize, reason: .alreadyOptimal), nil)
        }
        let written = writing.withLock { _ -> Swift.Result<BackupStore.ID, any Error>? in
            guard !Task.isCancelled else { return nil }
            return Swift.Result {
                try placeVideo(temporary, for: file, into: folder, keepFileAttributes: options.keepFileAttributes)
            }
        }
        let backup: BackupStore.ID
        switch written {
        case nil: return (.cancelled, nil)
        case let .success(id)?: backup = id
        case .failure?: return (.failed(reason: "could not write the file"), nil)
        }
        history?.recordVideoLater(
            originalSize: originalSize, type: type, optimizedSize: size, preset: options.quality, backup: backup, run: runID
        )
        // No History entry in the outcome: the capsule offers no Compare for a video.
        return (.replaced(before: originalSize, after: size), HistoryStore.UserFileRun(backup: backup, originalType: type))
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
        _ file: URL, _ input: Data, from type: ImageType, to target: ImageType, limit: MaximumSizeLimit?, options: Options,
        into folder: OutputTarget?, run runID: HistoryStore.RunID
    ) async -> (ClipboardOutcome, HistoryStore.UserFileRun?, capped: Data?) {
        if let refusal = target.conversionRefusal(at: options.quality) { return (.skipped(refusal), nil, nil) }
        let converted: Data
        var capped: Data?
        do throws(EngineFailure) {
            // Over Maximum size (#119), the image capped at the highest quality is what is
            // converted: a PNG capped without loss, a JPEG re-encoded at the highest quality.
            capped = try await limit?.atHighestQuality(
                input, metadata: options.metadata, pureRustPNG: options.pureRustPNG,
                ownPNGQuantizer: options.ownPNGQuantizer, pureRustJPEG: options.pureRustJPEG, engine: engine
            )
            converted = try await engine.convert(
                capped ?? input, to: target, quality: options.quality, metadata: options.metadata, budget: nil,
                pureRustPNG: options.pureRustPNG, ownPNGQuantizer: options.ownPNGQuantizer, pureRustWebP: options.pureRustWebP,
                pureRustJPEG: options.pureRustJPEG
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
        // The capped image is written even when it is not smaller: the limit comes first.
        guard capped != nil || converted.count < input.count else {
            return (.unchanged(size: input.count, reason: .alreadyOptimal), nil, nil)
        }
        let (outcome, run) = save(
            converted, of: input, type, as: target, for: file, score: nil, hdr: nil, options: options, into: folder,
            run: runID
        )
        return (outcome, run, capped)
    }

    /// Writes `best`, the shrunk `input` in `target`, for `file` (`place`), unless Cancel came
    /// first, and records it in History with `score`, the engine's score of `best` (#153).
    private func save(
        _ best: Data, of input: Data, _ type: ImageType, as target: ImageType, for file: URL, score: Double?,
        hdr: HistoryEntry.HDR?,
        options: Options, into folder: OutputTarget?, run runID: HistoryStore.RunID
    ) -> (ClipboardOutcome, HistoryStore.UserFileRun?) {
        let name = target == type
            ? nil : "\((file.lastPathComponent as NSString).deletingPathExtension).\(target.fileExtension)"
        let written = writing.withLock { _ -> Swift.Result<BackupStore.ID, any Error>? in
            guard !Task.isCancelled else { return nil }
            return Swift.Result {
                try place(best, for: file, named: name, into: folder, keepFileAttributes: options.keepFileAttributes)
            }
        }
        let backup: BackupStore.ID
        switch written {
        case nil: return (.cancelled, nil)
        case let .success(id)?: backup = id
        case .failure(BackupStore.Failure.convertedFileNotWritten)?: return (.skipped(.convertedFileNotWritten), nil)
        case .failure?: return (.failed(reason: "could not write the file"), nil)
        }
        let entry = history?.recordLater(
            original: input, originalType: type, optimized: best, optimizedType: target, preset: options.quality,
            score: score, hdr: hdr, backup: backup, run: runID
        )
        let formats = FormatChange(from: type, to: target)
        return (
            .replaced(before: input.count, after: best.count, historyEntry: entry, hdr: hdr, formats: formats),
            HistoryStore.UserFileRun(backup: backup, originalType: type)
        )
    }
}
