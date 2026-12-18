import Foundation
import ScrunchDecoderProtocol
import ScrunchServiceProtocol
import UniformTypeIdentifiers

public enum ClipboardOutcome: Equatable, Sendable {
    /// The clipboard holds a changed image: smaller, or the same size with metadata blanked.
    /// `before` is the size of the original copy and `after` the size at the end of the run:
    /// with two tiers (#28), the final result, never both. `historyEntry` is the id of the
    /// History entry the run records; nil without History or with History Off. `hdr` is `kept`
    /// when the image is a smaller HDR image that is still HDR (#171): no Compare, which cannot
    /// show HDR. `formats` when a shrunk file was saved in another format (#159).
    case replaced(
        before: Int, after: Int, historyEntry: HistoryEntry.ID? = nil, hdr: HistoryEntry.HDR? = nil,
        formats: FormatChange? = nil
    )
    /// Several copied files (#73): `shrunk` of the `files` copied got smaller and went on the
    /// clipboard as new copies, each recorded in History on its own. `before` and `after` add
    /// up the sizes of those files only.
    case filesReplaced(shrunk: Int, files: Int, before: Int, after: Int)
    /// The clipboard holds the HDR image with the metadata the policy removes blanked where it
    /// was, the same size, every other byte as it was. `historyEntry` as for `replaced` (#13).
    case hdrMetadataRemoved(size: Int, historyEntry: HistoryEntry.ID? = nil)
    /// The clipboard holds the HDR image with the metadata the policy removes blanked where it
    /// was, the same size, but what made it HDR went with that metadata: it shows as SDR.
    /// `historyEntry` as for `replaced` (#13).
    case hdrFlattened(size: Int, historyEntry: HistoryEntry.ID? = nil)
    /// The engine left the image as it was, for this reason; the pasteboard is untouched.
    case unchanged(size: Int, reason: UnchangedReason)
    case noImage
    /// Automatic mode left the clipboard alone because of the clipboard policy.
    case skipped(SkipReason)
    /// The run was cancelled: automatic mode was paused, or the user chose Cancel (#172). The
    /// pasteboard is untouched. Only the user's Cancel is reported: a run that pausing stops
    /// writes nothing more and reports nothing.
    case cancelled
    /// A run of files the user sent (#175), from a drop, a watched folder or the Finder Service,
    /// was cancelled before it wrote a file: the files are as they were, and the clipboard was
    /// never touched.
    case filesCancelled
    /// The clipboard changed while the engine was running; the new contents are kept.
    case clipboardChanged
    /// The engine rejected the image data, or the decoder helper failed; the pasteboard is untouched.
    case failed(reason: String)
    /// macOS denies Scrunch clipboard access (Always Deny); nothing was read.
    case accessDenied
}

extension ClipboardOutcome {
    /// The History entry the run records; nil when it records none.
    public var historyEntry: HistoryEntry.ID? {
        switch self {
        case let .replaced(_, _, entry, _, _), let .hdrMetadataRemoved(_, entry), let .hdrFlattened(_, entry): entry
        default: nil
        }
    }

    /// Whether the run's capsule offers Compare (#51): a shrink History records. Not a smaller HDR
    /// image (#171): Compare shows decoded pixels, which do not show the HDR. Not a file saved as
    /// WebP or AVIF (#159): the engine does not decode those.
    public var offersCompare: Bool {
        guard case let .replaced(_, _, _?, hdr: nil, formats) = self else { return false }
        return formats.map { $0.to.isDecodable } ?? true
    }
}

/// Optimizes the PNG, JPEG, HEIC or AVIF (#114) on a pasteboard in place, keeping its format.
/// Neither the pasteboard work nor the engine runs on the main actor, so a large image or a slow
/// source app never blocks the UI.
public struct ClipboardOptimizer: Sendable {
    private let pasteboard: any Pasteboard
    private let engine: any Engine
    private let pasteContext: PasteContext?
    private let clock: RunClock
    private let original: OriginalKeeper?
    private let metadata: MetadataPolicy
    private let encoders: EncoderSwitches
    private let history: HistoryStore?
    private let copies: ShrunkCopyStore?
    private let skipShrunkFiles: Bool
    private let maximumSize: MaximumSize?
    /// Held while a copied video is shrunk and its result placed, so the Mac does not idle-sleep
    /// (#132).
    private let keepAwake: KeepAwake

    /// How often the final search checks for a new copy, which cancels it.
    public static let copyCheckInterval: Duration = .milliseconds(100)

    /// - Parameters:
    ///   - engine: in the app, an `XPCEngine`, so clipboard bytes are parsed only in the
    ///     sandboxed decoder helper.
    ///   - pasteContext: when set, every format is promised instead of written, made for
    ///     the app that pastes them (`PromisedFormats`).
    ///   - clock: times the checks for a new copy.
    ///   - original: when set, keeps the original of each image this run shrinks, for Restore Original.
    ///   - metadata: what every image this run writes keeps of the original's metadata, the
    ///     promised formats included.
    ///   - history: when set, records each run that shrinks the clipboard or blanks an HDR image's
    ///     metadata (#13): the original and the image the clipboard holds at the end, with the
    ///     preset. Never the source app.
    ///   - copies: when set, "Shrink copied image files" is on (#65): a copied PNG or JPEG file
    ///     is shrunk into a new copy here, and the clipboard gets that copy. The original file is
    ///     only read.
    ///   - encoders: the encoder choices (#198), for every engine request this run makes, the
    ///     promised formats' conversions included. With "Shrink HDR images" (#171) off, an HDR
    ///     image only has its metadata blanked in place, as before #171.
    ///   - skipShrunkFiles: "Skip files Scrunch already shrank" (#115): a copied file with
    ///     Scrunch's mark that still matches (`ShrunkMark`) is skipped.
    ///   - maximumSize: Maximum size (#119): a copied image or file over it is capped in the
    ///     final tier, and gets no first tier (`MaximumSizeLimit`). Nil, Off: every request is
    ///     as before.
    ///   - keepAwake: held while a copied video is shrunk and its result placed (#132). Tests pass
    ///     one with a fake activity.
    public init(
        pasteboard: any Pasteboard, engine: any Engine, pasteContext: PasteContext? = nil,
        clock: some Clock<Duration> = ContinuousClock(), original: OriginalKeeper? = nil,
        metadata: MetadataPolicy, history: HistoryStore? = nil, copies: ShrunkCopyStore? = nil,
        encoders: EncoderSwitches, skipShrunkFiles: Bool = true, maximumSize: MaximumSize? = nil,
        keepAwake: KeepAwake = .forVideos
    ) {
        self.pasteboard = pasteboard
        self.engine = engine
        self.pasteContext = pasteContext
        self.clock = RunClock(clock)
        self.original = original
        self.metadata = metadata
        self.history = history
        self.copies = copies
        self.encoders = encoders
        self.skipShrunkFiles = skipShrunkFiles
        self.maximumSize = maximumSize
        self.keepAwake = keepAwake
    }

    /// Automatic mode: optimizes only when `ClipboardPolicy` allows it, with the source app's
    /// preset rule when it has one, or else `quality`.
    public func runAutomatic(sourceApp: String?, rules: ClipboardRules, quality: QualityPreset) async -> ClipboardOutcome {
        original?.offerVideo(nil)
        let (types, checked) = await pasteboard.itemTypes()
        let preset = rules.preset(for: sourceApp, global: quality)
        switch ClipboardPolicy.decide(items: types, sourceApp: sourceApp, rules: rules, shrinksFiles: copies != nil) {
        case let .skip(reason): return .skipped(reason)
        case .optimize: return await run(quality: preset, ifChangeCountIs: checked)
        case .optimizeFile: return await runFiles(quality: preset, items: types.count, ifChangeCountIs: checked)
        }
    }

    /// Optimizes the image on the pasteboard in two tiers (#28). First a fast lossless result
    /// goes on the clipboard, when one is smaller or has metadata removed. Then the full search for `quality` runs on the
    /// original to its end, with no time limit (#172), and its result replaces the fast one only
    /// when it is smaller. A new copy cancels the search.
    /// The outcome counts the run once, from the original to what the clipboard holds at the
    /// end. When the calling task is cancelled, nothing more is written.
    /// With "Shrink copied image files" on, copied files take the same path as in automatic
    /// mode (#65, #73); a clipboard Scrunch wrote a copy to is not shrunk again.
    public func run(quality: QualityPreset) async -> ClipboardOutcome {
        original?.offerVideo(nil)
        if copies != nil {
            let (types, checked) = await pasteboard.itemTypes()
            switch ClipboardPolicy.decideFiles(items: types) {
            case nil: break
            case let .skip(reason)?: return .skipped(reason)
            case .optimize?, .optimizeFile?: return await runFiles(quality: quality, items: types.count, ifChangeCountIs: checked)
            }
        }
        return await run(quality: quality, ifChangeCountIs: nil)
    }

    /// Where a run writes its result.
    private enum Target {
        /// Over the image on the clipboard.
        case clipboardImage
        /// Into a new copy of the copied file at `index`, put on the clipboard in that file's
        /// place as a file URL with its image (#65, #73).
        case copy(at: Int, of: FileRun)
    }

    /// One run over copied files: the files, the copies on the clipboard so far by the index of
    /// the file each replaces, and the change count right after the run's last write.
    private final class FileRun {
        let files: [URL]
        let store: ShrunkCopyStore
        var copies: [Int: ShrunkFile] = [:]
        var changeCount: Int

        init(files: [URL], store: ShrunkCopyStore, changeCount: Int) {
            self.files = files
            self.store = store
            self.changeCount = changeCount
        }
    }

    /// - Parameter expected: the change count the policy checked; a newer copy is left alone.
    private func run(quality: QualityPreset, ifChangeCountIs expected: Int?) async -> ClipboardOutcome {
        guard let image = await pasteboard.readImage() else { return .noImage }
        if let expected, image.changeCount != expected { return .clipboardChanged }
        return await optimize(image, into: .clipboardImage, quality: quality)
    }

    /// The copied files, one item each: shrinks each PNG or JPEG into a new copy, one after
    /// another, each as `run` shrinks an image (#65, #73). Every other file
    /// stays on the clipboard as it is, in its place. A new copy stops the run.
    private func runFiles(quality: QualityPreset, items: Int, ifChangeCountIs expected: Int) async -> ClipboardOutcome {
        guard let copies else { return .skipped(.fileURL) }
        let (urls, changeCount) = await pasteboard.fileURLs()
        guard changeCount == expected else { return .clipboardChanged }
        guard !urls.isEmpty, urls.count == items else { return .skipped(.fileNotAvailable) }
        let run = FileRun(files: urls, store: copies, changeCount: changeCount)
        return await CopiedFile.shrinkEach(urls, skipShrunkFiles: skipShrunkFiles) {
            await pasteboard.changeCount != run.changeCount ? .clipboardChanged : nil
        } shrink: { index, data, type in
            let image = ClipboardImage(data: data, type: type, changeCount: run.changeCount)
            return await optimize(image, into: .copy(at: index, of: run), quality: quality)
        } video: { index, type in
            await shrinkVideo(at: index, of: run, type: type, quality: quality)
        }
    }

    /// A copied MP4 or MOV (#125): the helper shrinks it through file handles into a new copy,
    /// which goes on the clipboard in the file's place, as its file URL only, when it is smaller.
    /// The copied file is only read. A new copy cancels the shrink. A run's one copied video,
    /// shrunk or left as it is, is offered Remove audio (#127) when it has audio, and the minus
    /// button and Crop (#129).
    private func shrinkVideo(at index: Int, of run: FileRun, type: ImageType, quality: QualityPreset) async -> ClipboardOutcome {
        // Held until the result is placed, not only while the helper works (#132).
        await keepAwake.run {
            let file = run.files[index]
            // Never through a symbolic link, and only a regular file: the file can be replaced
            // after its first bytes were read (#299).
            guard let opened = CopiedFile.openRegularFile(file) else { return .skipped(.fileNotAvailable) }
            let input = opened.handle
            let originalSize = Int(opened.info.st_size)
            let copy: URL
            let output: FileHandle
            do {
                copy = try run.store.save(Data(), named: file.lastPathComponent)
                output = try FileHandle(forWritingTo: copy)
            } catch {
                try? input.close()
                return .failed(reason: "could not save the shrunk copy")
            }
            let changeCount = run.changeCount
            let shrunk = await cancellingOnNewCopy(since: changeCount, cancelled: Result<VideoOutcome, EngineFailure>.failure(.cancelled)) {
                do throws(EngineFailure) {
                    return .success(try await engine.shrinkVideo(
                        input: input, output: output, type: type, quality: quality, metadata: metadata
                    ))
                } catch {
                    return .failure(error)
                }
            }
            try? input.close()
            try? output.close()
            let size = (try? copy.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? nil
            let outcome: ClipboardOutcome
            switch shrunk {
            case nil: outcome = .clipboardChanged
            case .failure(.cancelled)?: outcome = .cancelled
            case let .failure(error)?: outcome = .failed(reason: error.reason)
            case let .success(.unchanged(reason, facts))?:
                outcome = .unchanged(size: originalSize, reason: reason)
                offerVideo(file, type, facts: facts, outcome: outcome, of: run, current: file, entry: nil, quality: quality)
            // Never a larger file, whatever the helper says: the size on disk decides.
            case let .success(.shrunk(result))?:
                guard let size, size == result.size, size < originalSize else {
                    outcome = .unchanged(size: originalSize, reason: .alreadyOptimal)
                    offerVideo(
                        file, type, facts: VideoOutcome.shrunk(result).facts, outcome: outcome, of: run, current: file, entry: nil,
                        quality: quality
                    )
                    break
                }
                var onClipboard = run.copies
                onClipboard[index] = ShrunkFile(url: copy, image: Data(), type: type)
                let fileItems = run.files.map { [PasteboardEntry(type: UTType.fileURL.identifier, data: Data($0.absoluteString.utf8))] }
                guard let written = await Self.putCopy(
                    copy, in: onClipboard, store: run.store, pasteboard: pasteboard, keeper: original, fallback: fileItems,
                    changeCount: changeCount
                ) else {
                    return .clipboardChanged
                }
                run.copies = onClipboard
                run.changeCount = written
                let entry = history?.recordSizesLater(
                    originalSize: originalSize, type: type, optimizedSize: size, preset: quality, originalFile: file
                )
                let replaced = ClipboardOutcome.replaced(before: originalSize, after: size)
                offerVideo(
                    file, type, facts: VideoOutcome.shrunk(result).facts, outcome: replaced, of: run, current: copy, entry: entry,
                    quality: quality
                )
                return replaced
            }
            run.store.discard(copy)
            return outcome
        }
    }

    /// Puts `files`, which hold `copy`, a new copy in `store`, on the clipboard in place of the
    /// one at `changeCount`, `copy` marked as Scrunch's (#115), and keeps what the clipboard held
    /// in `keeper` for Undo: its kept original, or else `fallback`. Returns the new change count;
    /// nil, and `copy` discarded, after a new copy or when there is no original for Undo.
    /// For a copied video (#125) and Remove audio (#127).
    static func putCopy(
        _ copy: URL, in files: [Int: ShrunkFile], store: ShrunkCopyStore, pasteboard: any Pasteboard,
        keeper: OriginalKeeper?, fallback: [[PasteboardEntry]]? = nil, changeCount: Int
    ) async -> Int? {
        ShrunkMark.mark(copy)
        guard let kept = await keeper?.original(before: changeCount) ?? fallback,
              let written = await pasteboard.writeFiles(files, ifChangeCountIs: changeCount)
        else {
            store.discard(copy)
            return nil
        }
        store.commit(files.values.map(\.url), wroteAt: written)
        keeper?.keep(kept, wroteAt: written)
        return written
    }

    /// Offers the capsule's Remove audio (#127), when it has audio, and the minus button and Crop
    /// (#129) for `file`, a run's one copied video, shrunk or left as it is (`outcome`): the
    /// clipboard holds `current`, the run's copy with History's `entry`, or the file itself.
    private func offerVideo(
        _ file: URL, _ type: ImageType, facts: VideoFacts, outcome: ClipboardOutcome, of run: FileRun, current: URL,
        entry: HistoryEntry.ID?, quality: QualityPreset
    ) {
        // A copied video is not offered Convert, to GIF or to WebM.
        let offers = VideoSource.Offers(facts: facts, outcome: outcome, offersConvert: false)
        guard run.files.count == 1, let original, offers.any else { return }
        let originalSize: Int
        switch outcome {
        case let .replaced(before, _, _, _, _): originalSize = before
        case let .unchanged(size, _): originalSize = size
        default: return
        }
        let copy = VideoSource.ClipboardCopy(
            pasteboard: pasteboard, store: run.store, keeper: original, current: current, changeCount: run.changeCount,
            historyEntry: entry
        )
        original.offerVideo(VideoSource(
            original: file, type: type, originalSize: originalSize, preset: quality, metadata: metadata, facts: facts,
            offers: offers, destination: .clipboard(copy)
        ))
    }

    /// The outcome of a run over several files, from each image file's outcome in order.
    static func total(_ outcomes: [ClipboardOutcome], of files: Int) -> ClipboardOutcome {
        // Only a smaller copy is written over several files (`optimize`'s `onlySmaller`).
        let written = outcomes.compactMap { outcome -> (before: Int, after: Int)? in
            if case let .replaced(before, after, _, _, _) = outcome { return (before, after) }
            return nil
        }
        if !written.isEmpty {
            return .filesReplaced(
                shrunk: written.count, files: files, before: written.map(\.before).reduce(0, +), after: written.map(\.after).reduce(0, +)
            )
        }
        // Nothing written: a stop, or else no file got smaller.
        if let last = outcomes.last, last == .cancelled || last == .clipboardChanged { return last }
        let unchanged = outcomes.compactMap { outcome -> (size: Int, reason: UnchangedReason)? in
            if case let .unchanged(size, reason) = outcome { return (size, reason) }
            return nil
        }
        guard !unchanged.isEmpty else { return outcomes.first ?? .clipboardChanged }
        // A reason every file shares, such as HDR when all are HDR images; else a PDF's attachments
        // (#134) when any has them, since that reason says how to shrink it; else Already optimal.
        let first = unchanged[0].reason
        let reason: UnchangedReason = if unchanged.allSatisfy({ $0.reason == first }) {
            first
        } else if unchanged.contains(where: { $0.reason == .hasAttachment }) {
            .hasAttachment
        } else {
            .alreadyOptimal
        }
        return .unchanged(size: unchanged.map(\.size).reduce(0, +), reason: reason)
    }

    private func optimize(_ image: ClipboardImage, into target: Target, quality: QualityPreset) async -> ClipboardOutcome {
        let input = image.data
        // Maximum size (#119): an image over it is capped in the final tier, with no first tier.
        let limit = await MaximumSizeLimit.of(input, maximumSize: maximumSize, engine: engine)
        // Over several copied files, a file that does not get smaller is not shrunk: it keeps
        // its original item, so an HDR result or a same-size result is not written (#73). A file
        // over Maximum size (#119) is written capped even so: the limit comes first.
        let onlySmaller = if case let .copy(_, run) = target { run.files.count > 1 } else { false }
        // A copy goes on the clipboard as it is, with no promised formats.
        let pasteContext = if case .clipboardImage = target { self.pasteContext } else { PasteContext?.none }
        // Shared by both writes' promised formats, so a conversion started for the fast tier
        // serves the final result too (#5). Made for this copy only.
        // A Retina screenshot is halved from the copy (#120).
        let conversions = pasteContext.map { context in
            CopyConversions(
                original: input, metadata: metadata, encoders: encoders, engine: engine, screenshot: input,
                maximumSize: context.maximumSize
            )
        }
        // The copied file the run shrinks, so History's Restore puts it back (#79).
        let originalFile = if case let .copy(index, run) = target { run.files[index] } else { URL?.none }
        /// `transparent` comes with the engine's result, read from pixels it decoded anyway.
        func promise(_ optimized: Data, transparent: Bool) -> PromisedFormats? {
            guard let pasteContext, let conversions else { return nil }
            return PromisedFormats(
                conversions: conversions, copied: image.type, optimized: optimized, opaque: !transparent,
                quality: quality, context: pasteContext
            )
        }
        /// The formats a downscale of this copy (#116) is promised in, as this write's are, made
        /// from the downscaled image: the original is larger than the result now is. A
        /// conversion (#122) is promised in its own format first. `screenshot` is what a halving
        /// paste rule halves (#120): the copy, for a copy capped at Maximum size; nil for a size
        /// the user chose.
        func downscalePromise(transparent: Bool, screenshot: Data? = nil) -> DownscalePromise? {
            guard let pasteContext else { return nil }
            let (metadata, encoders, engine) = (metadata, encoders, engine)
            return { downscaled, type in
                PromisedFormats(
                    original: downscaled, copied: type, optimized: downscaled, opaque: !transparent, quality: quality,
                    metadata: metadata, encoders: encoders, engine: engine, context: pasteContext, screenshot: screenshot
                )
            }
        }
        /// The run ends with `written` on the clipboard: records it in History, without waiting
        /// for the disk. `hdr` is `kept` for a smaller HDR image that is still HDR (#171). `score`
        /// is the engine's score of `written`, for Compare (#153).
        func replaced(by written: Data, score: Double? = nil, hdr: HistoryEntry.HDR? = nil) -> ClipboardOutcome {
            let entry = history?.recordLater(
                original: input, originalType: image.type, optimized: written, optimizedType: image.type, preset: quality,
                score: score, hdr: hdr, originalFile: originalFile
            )
            return .replaced(before: input.count, after: written.count, historyEntry: entry, hdr: hdr)
        }
        /// The run ends with the HDR image `blanked` on the clipboard, the same size as the
        /// original: records it in History with what happened to its HDR.
        func hdr(_ blanked: Data, _ hdr: HistoryEntry.HDR) -> ClipboardOutcome {
            let entry = history?.recordLater(
                original: input, originalType: image.type, optimized: blanked, optimizedType: image.type, preset: quality, hdr: hdr,
                originalFile: originalFile
            )
            switch hdr {
            case .kept: return .hdrMetadataRemoved(size: input.count, historyEntry: entry)
            case .lost: return .hdrFlattened(size: input.count, historyEntry: entry)
            }
        }

        /// Why a copy could not be saved, so the run reports it instead of a clipboard change.
        var saveFailure: String?
        /// What a run whose write wrote nothing ends with.
        func notWritten() -> ClipboardOutcome {
            saveFailure.map { .failed(reason: $0) } ?? .clipboardChanged
        }

        /// Writes `data` over what the clipboard holds now; returns the new change count, or nil
        /// when the clipboard changed. `transparent` is from the engine's result; HDR results are
        /// JPEGs, so never transparent. `capped`: `data` is the image capped at Maximum size
        /// (#119).
        func write(_ data: Data, transparent: Bool = false, capped: Bool = false, over changeCount: Int) async -> Int? {
            if case let .copy(index, run) = target {
                return await writeCopy(data, at: index, of: run, over: changeCount)
            }
            // A capped image (#119) is promised in formats made from it, as a downscale is: the
            // original is over the limit.
            let promise = capped
                ? downscalePromise(transparent: transparent, screenshot: input)?(data, image.type)
                : promise(data, transparent: transparent)
            // Warming starts before the write, so a clipboard manager that reads every type right
            // after it finds more of them ready.
            promise?.prepare()
            let kept = await original?.original(before: changeCount)
            guard let written = await pasteboard.replaceImage(data, type: image.type, promising: promise, ifChangeCountIs: changeCount) else {
                promise?.finish()
                return nil
            }
            if let kept {
                let source = DownscaleSource(original: input, type: image.type, preset: quality, capped: capped ? data : nil)
                original?.keep(kept, wroteAt: written, source: source, promise: downscalePromise(transparent: transparent))
            }
            return written
        }

        /// Saves `data` as a new copy of the file at `index` and puts it on the clipboard in that
        /// file's place, with the run's other copies. The kept original is the clipboard as
        /// copied, or at least the file URLs, so Undo puts the original files back.
        /// `type`: the copy's type when it is not the copied file's, a sound's MP3 or AAC (#139),
        /// which gets that type's extension.
        func writeCopy(_ data: Data, at index: Int, of run: FileRun, as type: ImageType? = nil, over changeCount: Int) async -> Int? {
            var kept: [[PasteboardEntry]]?
            if let original {
                let fileItems = run.files.map { [PasteboardEntry(type: UTType.fileURL.identifier, data: Data($0.absoluteString.utf8))] }
                kept = await original.original(before: changeCount) ?? fileItems
            }
            let copy: URL
            do {
                let name = run.files[index].lastPathComponent
                copy = try run.store.save(data, named: type.map {
                    "\((name as NSString).deletingPathExtension).\($0.fileExtension)"
                } ?? name)
            } catch {
                saveFailure = "could not save the shrunk copy"
                return nil
            }
            // The shrunk copy gets the Shrunk mark (#115); `save` makes no later change to it.
            ShrunkMark.mark(copy)
            var onClipboard = run.copies
            onClipboard[index] = ShrunkFile(url: copy, image: data, type: type ?? image.type)
            guard let written = await pasteboard.writeFiles(onClipboard, ifChangeCountIs: changeCount) else {
                run.store.discard(copy)
                return nil
            }
            run.copies = onClipboard
            run.changeCount = written
            run.store.commit(onClipboard.values.map(\.url), wroteAt: written)
            if let kept { original?.keep(kept, wroteAt: written) }
            return written
        }

        // A copied sound (#139) becomes an MP3 or AAC copy in one step, as a dropped one does.
        if let sound = image.type.shrunkSoundType, case let .copy(index, run) = target {
            if let refusal = sound.conversionRefusal(at: quality) { return .skipped(refusal) }
            let conversion: Swift.Result<Data, EngineFailure>? = await cancellingOnNewCopy(
                since: image.changeCount, cancelled: .failure(.cancelled)
            ) { [engine, metadata, encoders] in
                do throws(EngineFailure) {
                    // A sound's conversion reads none of the encoder choices: the run's value
                    // goes along, and the helper's audio branch in `DecoderService.convert`
                    // ignores it.
                    return .success(try await engine.convert(
                        input, to: sound, quality: quality, metadata: metadata, budget: nil, encoders: encoders
                    ))
                } catch {
                    return .failure(error)
                }
            }
            switch conversion {
            case nil: return .clipboardChanged
            case .failure(.cancelled)?: return .cancelled
            case let .failure(error)?: return .failed(reason: error.reason)
            case let .success(converted)? where converted.count < input.count:
                guard await writeCopy(converted, at: index, of: run, as: sound, over: image.changeCount) != nil else {
                    return notWritten()
                }
                let entry = history?.recordLater(
                    original: input, originalType: image.type, optimized: converted, optimizedType: sound, preset: quality,
                    originalFile: originalFile
                )
                return .replaced(
                    before: input.count, after: converted.count, historyEntry: entry,
                    formats: FormatChange(from: image.type, to: sound)
                )
            case .success?: return .unchanged(size: input.count, reason: .alreadyOptimal)
            }
        }

        // Tier 1: what the clipboard holds after it, and the change count to write over. A JPEG
        // has no fast lossless step, but when the policy removes metadata the fast step removes
        // it, so the copy does not keep it if the final search fails or is cancelled. A failed
        // fast step leaves the final search to try. An image over Maximum size (#119) has no tier
        // 1: its result would be over the limit.
        var current = (size: input.count, changeCount: image.changeCount)
        // What the run ends with when tier 1's write is the last; evaluated only then, so History
        // records the run once.
        var firstWrite: (() -> ClipboardOutcome)?
        if limit == nil, ShrinkTiers.runsFast(image.type, metadata: metadata) {
            switch await ShrinkTiers.outcome(of: { () async throws(EngineFailure) in try await engine.optimizeFast(input, metadata: metadata, encoders: encoders) }) {
            case .cancelled: return .cancelled
            // `optimizeFast` only blanks an HDR image's metadata: it never shrinks one.
            case .failed, .unchanged, .hdrShrunk: break
            case .hdrMetadataRemoved where onlySmaller, .hdrFlattened where onlySmaller: break
            case let .changed(fast, _, _) where onlySmaller && fast.count >= input.count: break
            case let .changed(fast, transparent, score):
                guard let written = await write(fast, transparent: transparent, over: current.changeCount) else {
                    return notWritten()
                }
                current = (fast.count, written)
                firstWrite = { replaced(by: fast, score: score) }
            case let .hdrMetadataRemoved(blanked):
                guard let written = await write(blanked, over: current.changeCount) else { return notWritten() }
                current = (blanked.count, written)
                firstWrite = { hdr(blanked, .kept) }
            case let .hdrFlattened(blanked):
                guard let written = await write(blanked, over: current.changeCount) else { return notWritten() }
                current = (blanked.count, written)
                firstWrite = { hdr(blanked, .lost) }
            }
        }

        // Tier 2: the full search, on the original, to its end (#172); over Maximum size, the
        // capped image (#119). Its result replaces tier 1's only when it is smaller; when tier 1
        // wrote nothing, any changed image goes on the clipboard, even at the same size (metadata
        // blanked where it is). A new copy or a cancelled run cancels the search; what tier 1
        // wrote stays.
        let fullSearch: @Sendable () async throws(EngineFailure) -> OptimizeOutcome = {
            try await engine.optimize(
                input, quality: quality, metadata: metadata, budget: nil, encoders: encoders
            )
        }
        let finalTier: (outcome: RequestOutcome, capped: Bool)? = await cancellingOnNewCopy(
            since: current.changeCount, cancelled: (.cancelled, false)
        ) {
            guard let limit else { return (await ShrinkTiers.outcome(of: fullSearch), false) }
            return await limit.finalTier(
                input, quality: quality, metadata: metadata, encoders: encoders, engine: engine, otherwise: fullSearch
            )
        }
        let (final, capped) = (finalTier?.outcome, finalTier?.capped == true)
        switch final {
        case let .changed(optimized, transparent, score)? where (firstWrite == nil || optimized.count < current.size)
            && !(onlySmaller && !capped && optimized.count >= input.count):
            guard await write(optimized, transparent: transparent, capped: capped, over: current.changeCount) != nil else {
                return firstWrite?() ?? notWritten()
            }
            return replaced(by: optimized, score: score)
        // Smaller than the original, so written over several files too (#171).
        case let .hdrShrunk(optimized, score)? where firstWrite == nil || optimized.count < current.size:
            guard await write(optimized, over: current.changeCount) != nil else { return firstWrite?() ?? notWritten() }
            return replaced(by: optimized, score: score, hdr: .kept)
        case let .hdrMetadataRemoved(blanked)? where firstWrite == nil && !onlySmaller:
            guard await write(blanked, over: current.changeCount) != nil else { return notWritten() }
            return hdr(blanked, .kept)
        case let .hdrFlattened(blanked)? where firstWrite == nil && !onlySmaller:
            guard await write(blanked, over: current.changeCount) != nil else { return notWritten() }
            return hdr(blanked, .lost)
        default:
            break
        }
        if let firstWrite { return firstWrite() }
        switch final {
        case nil: return .clipboardChanged
        case .cancelled: return .cancelled
        case let .failed(reason): return .failed(reason: reason)
        case let .unchanged(reason): return .unchanged(size: input.count, reason: reason)
        // Not written over several files: no smaller copy, or only the HDR metadata blanked.
        case .changed where onlySmaller: return .unchanged(size: input.count, reason: .alreadyOptimal)
        case .hdrMetadataRemoved where onlySmaller, .hdrFlattened where onlySmaller:
            return .unchanged(size: input.count, reason: .hdr)
        // Written above: with no tier 1 write, every changed image goes on the clipboard.
        case .changed, .hdrMetadataRemoved, .hdrShrunk, .hdrFlattened: return .clipboardChanged
        }
    }

    /// Runs `request` while checking the pasteboard every `copyCheckInterval`. When its change
    /// count moves past `changeCount`, cancels the request and returns nil; when the run is
    /// cancelled first, `cancelled`.
    private func cancellingOnNewCopy<Outcome: Sendable>(
        since changeCount: Int, cancelled: Outcome, _ request: @escaping @Sendable () async -> Outcome
    ) async -> Outcome? {
        await withTaskGroup(of: Outcome?.self) { group in
            group.addTask { await request() }
            group.addTask {
                while (try? await clock.sleep(Self.copyCheckInterval)) != nil {
                    if await pasteboard.changeCount != changeCount { return nil }
                }
                return cancelled
            }
            let first = await group.next() ?? cancelled
            group.cancelAll()
            return first
        }
    }
}

/// The parts of a `Clock` a run uses, so any clock can be injected.
struct RunClock: Sendable {
    let sleep: @Sendable (Duration) async throws -> Void

    init<C: Clock<Duration>>(_ clock: C) {
        sleep = { try await clock.sleep(for: $0) }
    }
}

/// What one engine request gave, with a cancelled calling task taking precedence.
enum RequestOutcome {
    case changed(Data, transparent: Bool, score: Double?)
    case hdrMetadataRemoved(Data)
    case hdrShrunk(Data, score: Double?)
    case hdrFlattened(Data)
    case unchanged(UnchangedReason)
    case failed(String)
    case cancelled
}

/// The two tiers of a shrink (#28), for the clipboard, copied files and dropped files (#103):
/// a fast lossless result first, then the full search, with no time limit (#172). Each caller
/// decides what it writes, and when.
enum ShrinkTiers {
    /// Whether the fast tier runs. A JPEG has no fast lossless step, but when the policy removes
    /// metadata the fast step removes it.
    static func runsFast(_ type: ImageType, metadata: MetadataPolicy) -> Bool {
        type == .png || !metadata.keepsEverything
    }

    static func outcome(of request: () async throws(EngineFailure) -> OptimizeOutcome) async -> RequestOutcome {
        let result: Result<OptimizeOutcome, EngineFailure>
        do throws(EngineFailure) {
            result = .success(try await request())
        } catch {
            result = .failure(error)
        }
        if Task.isCancelled { return .cancelled }
        switch result {
        case let .failure(failure): return .failed(failure.reason)
        case let .success(.unchanged(reason)): return .unchanged(reason)
        case let .success(.changed(data, transparent, score)): return .changed(data, transparent: transparent, score: score)
        case let .success(.hdrMetadataRemoved(data)): return .hdrMetadataRemoved(data)
        case let .success(.hdrShrunk(data, score)): return .hdrShrunk(data, score: score)
        case let .success(.hdrFlattened(data)): return .hdrFlattened(data)
        }
    }
}
