import Foundation

/// What the result capsule shows (docs/design/README.md, "Result capsule"): Shrinking during a
/// slow run, the run's result after it, or nothing. Sizes are formatted for display: "2.4 MB",
/// "380 KB", "−84%".
public enum ResultCapsule: Equatable, Sendable {
    /// A run still in progress after `ResultCapsuleModel.shrinkingDelay`: "Shrinking…", with a
    /// system progress view (#64), then Cancel, which stops the run (#172). As tall as Shrunk,
    /// so the button fits. It turns into the run's result.
    case shrinking
    /// "2.4 MB → **380 KB**", with the percent change, and Undo. `formats` when the shrunk file
    /// was saved in another format (#159): "PNG → WebP" beside the percent change. `dimensions`
    /// after a press of the minus button (#116): the new size in pixels.
    case shrunk(before: String, after: String, change: String, formats: FormatChange? = nil, dimensions: PixelSize? = nil)
    /// Several copied files (#73): "Shrunk 3 of 5", "**3.7 MB** saved", and Undo. No Compare:
    /// each file is its own History entry.
    case shrunkFiles(shrunk: Int, of: Int, saved: String)
    /// "**Already optimal**", "512 KB, no change". No buttons.
    case alreadyOptimal(size: String)
    /// Smaller and quieter: "Skipped: Figma rule". No buttons.
    case skipped(reason: String)
    /// Quiet, like Skipped: "HDR image: metadata removed, HDR lost", with Undo (#13). No Compare.
    case hdrLost
    /// Restore Original put the original back (#79): quiet, like Skipped, with a check symbol.
    case restored
    /// Restore put the original back in the user file Scrunch wrote over (#105): like Restored.
    case restoredInFile
    /// Restore found the shrunk file Scrunch wrote in the output folder (#109) changed since, or
    /// moved, and kept it: like Restored.
    case restoredCopyKept
    /// Restore could not delete the shrunk file Scrunch wrote in the output folder (#109): like
    /// File not written, with a warning symbol.
    case copyNotDeleted
    /// Undo of several shrunk files in the output folder (#109) could not delete `count` of
    /// them: like Could not delete, with a warning symbol.
    case copiesNotDeleted(count: Int)
    /// Restore found the user file Scrunch wrote over moved or gone, and put its original on the
    /// clipboard as a new file (#105): like Restored.
    case restoredAsNewFile
    /// Undo of a drop (#103) put `inFile` originals back in their files and the originals of
    /// `onClipboard` others on the clipboard, as new files; the originals of `lost` others could
    /// not be put back (#169): like Restored, with a warning symbol when `lost` is not 0.
    case restoredFiles(inFile: Int, onClipboard: Int, lost: Int)
    /// Restore could not write the original back into the user file, and put it on the
    /// clipboard as a new file (#105): like Original missing, with a warning symbol.
    case fileNotWritten
    /// Restore found the user file changed since Scrunch wrote it, left it as it is, and put its
    /// original on the clipboard as a new file (#105): like Restored.
    case fileChanged
    /// Restore found the backup of the user file gone, left the file as it is, and put History's
    /// copy of the original on the clipboard as a new file (#105): like Restored.
    case backupMissing
    /// Restore Original found the original gone and wrote nothing (#79): quiet, with a warning
    /// symbol.
    case originalMissing
    /// Fit under (#121) put a result of at most `limit` where the run put its result, on the
    /// clipboard or in the user file: Shrunk's sizes, from the original, then `fitNote`, Undo and
    /// Fit under, for another size. No Compare.
    case fitted(before: String, after: String, change: String, limit: String, downscaled: Bool)
    /// Fit under found the result already at or under `limit`, and changed nothing: quiet, with a
    /// check symbol.
    case alreadyUnder(limit: String)
    /// Fit under found nothing that fits under `limit`, and the result stays as it was: quiet,
    /// with a warning symbol.
    case doesNotFit(limit: String)

    /// The sizes Fit under offers (#121), in bytes, in `FileSize`'s units: 1 MB is 1,000,000
    /// bytes, as the capsule shows sizes.
    public static let fitUnderLimits = [1, 8, 10, 25].map { $0 * 1_000_000 }

    /// Whether the capsule showing `content` offers Fit under for a run's one PDF (#136), with
    /// the same sizes as for an image: a PDF the run shrank or left as it is, already optimal,
    /// which has a `PDFSource`, while its Shrunk or Already optimal capsule shows. A PDF the run
    /// skipped, signed (#135), or left for its attachments has none.
    public static func offersPDFFitUnder(_ pdf: PDFSource?, showing content: ResultCapsule?) -> Bool {
        guard pdf != nil else { return false }
        switch content {
        case .shrunk?, .alreadyOptimal?: return true
        default: return false
        }
    }

    /// The formats Convert offers (#122) for a result in `format`: WebP, AVIF, JPEG and PNG, in
    /// that order, without the result's own format. For a video, GIF (#126) and WebM (#130); a
    /// video's own result offers those of them its `VideoSource.convertFormats` says.
    public static func convertFormats(from format: ImageType) -> [ImageType] {
        if format.isVideo { return videoConvertFormats }
        return [.webp, .avif, .jpeg, .png].filter { $0 != format }
    }

    /// The formats Convert offers for any video, MP4 or MOV, in the menu's order.
    public static let videoConvertFormats: [ImageType] = [.gif, .webm]

    /// The name of `format` in the Convert menu: its name, and for a WebM (#130) its video codec,
    /// "WebM (AV1)".
    public static func convertMenuTitle(for format: ImageType) -> String {
        format == .webm ? "WebM (AV1)" : format.name
    }

    /// What the HDR lost capsule shows and VoiceOver reads.
    public static let hdrLostText = "HDR image: metadata removed, HDR lost"
    /// What the Shrinking capsule shows and VoiceOver reads.
    public static let shrinkingText = "Shrinking…"
    /// What the Restored capsule shows and VoiceOver reads.
    public static let restoredText = "Original on the clipboard"
    /// What the Restored capsule shows for a user file put back in place (#105).
    public static let restoredInFileText = "Original restored"
    /// What the Restored capsule shows when the shrunk file in the output folder was edited or
    /// moved, so it stays (#109).
    public static let restoredCopyKeptText = "Original restored: the shrunk file was kept"
    /// What the capsule shows when the shrunk file in the output folder cannot be deleted (#109).
    public static let copyNotDeletedText = "Could not delete the shrunk file"
    /// What the capsule shows when Undo of several files could not delete `count` of the shrunk
    /// files in the output folder (#109); the originals never changed.
    public static func copiesNotDeletedText(count: Int) -> String {
        "Original restored; \(count) shrunk \(count == 1 ? "file" : "files") could not be deleted"
    }
    /// What the Restored capsule shows when the original goes on the clipboard as a new file:
    /// the user file is gone (#105), or a copied file's entry after a relaunch (#88).
    public static let restoredAsNewFileText = "Original on the clipboard as a new file"
    /// What the capsule shows after Undo of a drop that could not put every original back in
    /// its file (#103): how many went each way, with no count of 0 (#169).
    public static func restoredFilesText(inFile: Int, onClipboard: Int, lost: Int) -> String {
        if inFile == 0, lost == 0 {
            return onClipboard == 1 ? "1 original on the clipboard as a new file" : "\(onClipboard) originals on the clipboard as new files"
        }
        let parts = [(inFile, "restored"), (onClipboard, "on the clipboard"), (lost, "could not be restored")]
        return parts.filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: ", ")
    }
    /// What the File changed capsule shows (#105).
    public static let fileChangedText = "File changed since: original on the clipboard"
    /// What the Backup missing capsule shows (#105).
    public static let backupMissingText = "Backup is gone: original on the clipboard"
    /// What the File not written capsule shows (#105).
    public static let fileNotWrittenText = "Could not restore the file: original on the clipboard"
    /// What the Original missing capsule shows and VoiceOver reads.
    public static let originalMissingText = "Original is gone: nothing copied"

    /// What a History Restore shows (#79); nil when the clipboard changed while it wrote, and for
    /// a command-line entry's command (#256).
    public init?(_ restore: HistoryStore.RestoreResult) {
        switch restore {
        case .restored: self = .restored
        case .restoredInFile: self = .restoredInFile
        case .restoredCopyKept: self = .restoredCopyKept
        case .copyNotDeleted: self = .copyNotDeleted
        case let .copiesNotDeleted(count): self = .copiesNotDeleted(count: count)
        case .restoredAsNewFile: self = .restoredAsNewFile
        case let .restoredFiles(inFile, onClipboard, lost): self = .restoredFiles(inFile: inFile, onClipboard: onClipboard, lost: lost)
        case .fileNotWritten: self = .fileNotWritten
        case .fileChanged: self = .fileChanged
        case .backupMissing: self = .backupMissing
        case .originalMissing: self = .originalMissing
        // The app shows the command to run instead (#256).
        case .clipboardChanged, .restoreWithCommand: return nil
        }
    }

    /// What a Fit under run shows (#121); nil when nothing was fitted and nothing changed.
    public init?(_ fit: FitResult) {
        switch fit {
        case let .fitted(before, after, limit, downscaled):
            self = .fitted(
                before: FileSize.string(before), after: FileSize.string(after), change: FileSize.change(from: before, to: after),
                limit: FileSize.string(limit), downscaled: downscaled
            )
        case let .alreadyUnder(limit): self = .alreadyUnder(limit: FileSize.string(limit))
        case let .doesNotFit(limit): self = .doesNotFit(limit: FileSize.string(limit))
        case .notFitted: return nil
        }
    }

    /// What a Convert run shows (#122): the new size against the original's, both formats, and
    /// the pixel size after a press or a crop; Skipped when the format cannot take the image or
    /// the engine failed. Nil when nothing was converted and nothing changed.
    public init?(_ convert: ConvertResult) {
        switch convert {
        case let .converted(before, after, from, to, dimensions, toSDR):
            self = .shrunk(
                before: FileSize.string(before), after: FileSize.string(after), change: FileSize.change(from: before, to: after),
                formats: FormatChange(from: from, to: to, toSDR: toSDR), dimensions: dimensions
            )
        case let .unchanged(reason): self = .skipped(reason: reason.capsuleLabel ?? Self.couldNotConvertReason)
        case let .refused(reason): self = .skipped(reason: reason.capsuleLabel)
        case .failed: self = .skipped(reason: Self.couldNotConvertReason)
        case .notConverted: return nil
        }
    }

    /// What Remove audio shows (#127): the new size against the original's, as a shrunk result;
    /// Skipped when the helper failed. Nil when nothing was written and nothing changed.
    public init?(_ removal: AudioRemovalResult) {
        switch removal {
        case let .removed(before, after):
            self = .shrunk(
                before: FileSize.string(before), after: FileSize.string(after), change: FileSize.change(from: before, to: after),
                formats: nil, dimensions: nil
            )
        case .failed: self = .skipped(reason: Self.couldNotRemoveAudioReason)
        case .notRemoved: return nil
        }
    }

    /// What the Skipped capsule says when the helper did not remove a video's audio (#127).
    public static let couldNotRemoveAudioReason = "could not remove the audio"

    /// The help text of Shrink anyway (#135), in the capsule of a signed PDF left as it is.
    public static let shrinkAnywayHelp = "Shrink the PDF anyway: its digital signature becomes invalid"

    /// What the Skipped capsule says when the engine did not convert the result (#122).
    public static let couldNotConvertReason = "could not convert"

    /// What the Fitted capsule shows after the sizes: "under 1 MB", with ", downscaled" when the
    /// image took a smaller size. Nil for any other capsule.
    public var fitNote: String? {
        guard case let .fitted(_, _, _, limit, downscaled) = self else { return nil }
        return downscaled ? "under \(limit), downscaled" : "under \(limit)"
    }

    /// What the Already under capsule shows (#121).
    public static func alreadyUnderText(limit: String) -> String { "Already under \(limit)" }
    /// What the Does not fit capsule shows (#121).
    public static func doesNotFitText(limit: String) -> String { "Could not fit under \(limit)" }

    /// A press of the minus button (#116): the new size against the original's, and the new
    /// pixel dimensions.
    public init(_ pressed: ResultDownscaler.Pressed) {
        self = .shrunk(
            before: FileSize.string(pressed.originalSize), after: FileSize.string(pressed.size),
            change: FileSize.change(from: pressed.originalSize, to: pressed.size), formats: pressed.formats,
            dimensions: PixelSize(width: pressed.width, height: pressed.height)
        )
    }

    /// Nil when the outcome shows no capsule.
    public init?(_ outcome: ClipboardOutcome) {
        switch outcome {
        case let .replaced(before, after, _, _, _) where after == before:
            // No size change to show; the status line says metadata was removed.
            return nil
        case let .replaced(before, after, _, _, formats):
            self = .shrunk(
                before: FileSize.string(before), after: FileSize.string(after), change: FileSize.change(from: before, to: after),
                formats: formats
            )
        case let .filesReplaced(shrunk, files, before, after):
            self = .shrunkFiles(shrunk: shrunk, of: files, saved: FileSize.string(before - after))
        case let .unchanged(size, .alreadyOptimal):
            self = .alreadyOptimal(size: FileSize.string(size))
        case let .unchanged(_, reason):
            guard let label = reason.capsuleLabel else { return nil }
            self = .skipped(reason: label)
        case let .skipped(reason):
            if reason.isQuiet { return nil }
            self = .skipped(reason: reason.capsuleLabel)
        case .hdrFlattened:
            self = .hdrLost
        case .hdrMetadataRemoved, .noImage, .cancelled, .filesCancelled, .clipboardChanged, .failed, .accessDenied:
            return nil
        }
    }

    /// What VoiceOver reads and announces: the sizes in words, no arrow or minus sign.
    public var accessibilityLabel: String {
        switch self {
        case let .shrunk(before, after, change, formats, dimensions):
            let percent = change.trimmingCharacters(in: CharacterSet(charactersIn: "−+%"))
            // A conversion (#122) or a capped image (#119) can be larger than its original.
            let isLarger = change.hasPrefix("+")
            var shrunk = isLarger
                ? "Changed from \(Self.spoken(before)) to \(Self.spoken(after)), \(percent) percent larger"
                : "Shrunk from \(Self.spoken(before)) to \(Self.spoken(after)), \(percent) percent smaller"
            if let formats { shrunk += ", \(formats.spokenLabel)" }
            if let dimensions { shrunk += ", \(dimensions.spokenLabel)" }
            return shrunk
        case let .shrunkFiles(shrunk, files, saved):
            return "Shrunk \(shrunk) of \(files) files, \(Self.spoken(saved)) saved"
        case let .alreadyOptimal(size):
            return "Already optimal, \(Self.spoken(size)), no change"
        case let .skipped(reason):
            return "Skipped: \(reason)"
        case .hdrLost:
            return Self.hdrLostText
        case .shrinking:
            return Self.shrinkingText
        case .restored:
            return Self.restoredText
        case .restoredInFile:
            return Self.restoredInFileText
        case .restoredCopyKept:
            return Self.restoredCopyKeptText
        case .copyNotDeleted:
            return Self.copyNotDeletedText
        case let .copiesNotDeleted(count):
            return Self.copiesNotDeletedText(count: count)
        case .restoredAsNewFile:
            return Self.restoredAsNewFileText
        case let .restoredFiles(inFile, onClipboard, lost):
            return Self.restoredFilesText(inFile: inFile, onClipboard: onClipboard, lost: lost)
        case .fileNotWritten:
            return Self.fileNotWrittenText
        case .fileChanged:
            return Self.fileChangedText
        case .backupMissing:
            return Self.backupMissingText
        case .originalMissing:
            return Self.originalMissingText
        case let .fitted(before, after, change, limit, downscaled):
            let percent = change.trimmingCharacters(in: CharacterSet(charactersIn: "−%"))
            let fitted = "Fit under \(limit): shrunk from \(Self.spoken(before)) to \(Self.spoken(after)), \(percent) percent smaller"
            return downscaled ? "\(fitted), downscaled" : fitted
        case let .alreadyUnder(limit):
            return Self.alreadyUnderText(limit: limit)
        case let .doesNotFit(limit):
            return Self.doesNotFitText(limit: limit)
        }
    }

    /// The capsule has buttons: Undo, and Compare for Shrunk; Cancel for Shrinking (#172). Undo
    /// puts the original back on the clipboard: for HDR lost, the original with its HDR (#13).
    public var hasButtons: Bool {
        switch self {
        case .shrunk, .shrunkFiles, .hdrLost, .shrinking, .fitted: return true
        case .alreadyOptimal, .skipped, .alreadyUnder, .doesNotFit, .restored, .restoredInFile, .restoredCopyKept, .copyNotDeleted, .copiesNotDeleted,
             .restoredAsNewFile, .restoredFiles, .fileNotWritten, .fileChanged, .backupMissing,
             .originalMissing:
            return false
        }
    }

    /// The smaller, quieter capsule: a symbol and one line.
    public var isCompact: Bool {
        switch self {
        case .skipped, .hdrLost, .restored, .restoredInFile, .restoredCopyKept, .copyNotDeleted, .copiesNotDeleted,
             .restoredAsNewFile, .restoredFiles, .fileNotWritten, .fileChanged, .backupMissing,
             .originalMissing, .alreadyUnder, .doesNotFit:
            return true
        case .shrunk, .shrunkFiles, .alreadyOptimal, .shrinking, .fitted: return false
        }
    }

    /// Compare in the Shrunk capsule (#51): the History entry it opens, or nil for no Compare.
    /// Waits for the run's write; nil when its entry is not in `history`.
    public static func compare(_ outcome: ClipboardOutcome, in history: HistoryStore) async -> HistoryEntry.ID? {
        guard case .shrunk = ResultCapsule(outcome), outcome.offersCompare, let run = outcome.historyEntry else { return nil }
        return await history.entry(run)?.id
    }

    /// "2.4 MB" as "2.4 megabytes".
    private static func spoken(_ size: String) -> String {
        FileSize.spoken(formatted: size)
    }
}

public extension FitResult {
    /// Whether the capsule offers Fit under again after this fit (#121): after a fitted result,
    /// for another size, but not after Already under or Could not fit. Nil when nothing was
    /// fitted: the capsule keeps its minus button and Fit under as they were.
    var offersFitUnderAgain: Bool? {
        switch self {
        case .fitted: true
        case .alreadyUnder, .doesNotFit: false
        case .notFitted: nil
        }
    }
}

public extension ConvertResult {
    /// The result's format after this conversion, for Convert's menu (#122); nil when nothing was
    /// converted, and after a video's conversion to a GIF (#126), which converts no further.
    var convertedFormat: ImageType? {
        guard case let .converted(_, _, from, to, _, _) = self, !from.isVideo else { return nil }
        return to
    }

    /// Whether the capsule offers Fit under after this conversion (#121, #122): for a format the
    /// engine fits from the original's (`ImageType.fitsUnder(_:from:)`); not after a conversion
    /// that did not happen, whose capsule has no controls. Nil when nothing was converted: the
    /// capsule keeps its controls.
    var offersFitUnder: Bool? {
        switch self {
        case .notConverted: nil
        case let .converted(_, _, from, to, _, _): ImageType.fitsUnder(to, from: from)
        default: false
        }
    }
}

/// A size in pixels, as the result capsule shows it after a press of the minus button (#116) or
/// Crop (#118), of an image or a video (#129): "1512 × 982".
public extension PixelSize {
    /// "1512 × 982".
    var label: String { "\(width) × \(height)" }
    /// "1512 by 982 pixels", for VoiceOver.
    var spokenLabel: String { "\(width) by \(height) pixels" }
}

/// Which capsule shows, from a run's start to its result (docs/design/README.md, "Result
/// capsule"). A run still going after `shrinkingDelay` shows Shrinking; its result then takes the
/// same capsule, so it does not drop a second time. A faster run shows only its result. A run
/// that ends with no capsule to show (cancelled, a quiet skip) takes Shrinking away. With "Show
/// result capsule" off, no run shows a capsule; Restore Original's still does (#87). How long a
/// result stays is the presenter's job.
@MainActor
public final class ResultCapsuleModel {
    /// One capsule on screen. A new `id` drops a new capsule; a new `content` with the same `id`
    /// changes the capsule in place.
    public struct Shown: Equatable, Sendable {
        public let id: Int
        public let content: ResultCapsule
        /// The run the capsule shows; nil while Shrinking, and for Restore Original's capsule.
        public let outcome: ClipboardOutcome?
    }

    /// The first-result budget (ADR-0002): a run that ends sooner shows only its result.
    public static let shrinkingDelay: Duration = .milliseconds(150)

    /// What shows now, or nil.
    public private(set) var shown: Shown? {
        didSet { if shown != oldValue { onChange?(shown) } }
    }
    /// Called each time `shown` changes.
    public var onChange: ((Shown?) -> Void)?

    private let sleep: @Sendable (Duration) async throws -> Void
    private let isEnabled: () -> Bool
    /// Shows Shrinking once the delay is over, while the run has no result yet.
    private var shrinkingTask: Task<Void, Never>?
    private var lastID = 0

    /// - Parameter isEnabled: the "Show result capsule" setting, read at each run's change.
    public init(clock: some Clock<Duration> = ContinuousClock(), isEnabled: @escaping () -> Bool) {
        sleep = { try await clock.sleep(for: $0) }
        self.isEnabled = isEnabled
    }

    /// A run started.
    public func runStarted() {
        shrinkingTask?.cancel()
        shrinkingTask = Task { [weak self, sleep] in
            guard (try? await sleep(Self.shrinkingDelay)) != nil, !Task.isCancelled, let self else { return }
            shrinkingTask = nil
            guard isEnabled() else { return }
            shown = Shown(id: nextID(), content: .shrinking, outcome: nil)
        }
    }

    /// The run ended with `outcome`: its result takes the Shrinking capsule's place, or a new
    /// capsule drops. No capsule for it takes Shrinking away.
    public func show(_ outcome: ClipboardOutcome) {
        shrinkingTask?.cancel()
        shrinkingTask = nil
        guard isEnabled(), let content = ResultCapsule(outcome) else {
            if isShrinking { shown = nil }
            return
        }
        shown = Shown(id: isShrinking ? shown!.id : nextID(), content: content, outcome: outcome)
    }

    /// A Convert run ended (#122): its result takes the Shrinking capsule's place, or a new capsule
    /// drops, as for Fit under. Nothing converted takes Shrinking away.
    public func show(_ convert: ConvertResult) {
        showCapsuleAction(ResultCapsule(convert))
    }

    /// A Remove audio run ended (#127): its result takes the Shrinking capsule's place, or a new
    /// capsule drops, as for Convert. Nothing written takes Shrinking away.
    public func show(_ removal: AudioRemovalResult) {
        showCapsuleAction(ResultCapsule(removal))
    }

    /// A video's press of the minus button or crop ran as a run (#129): its new size takes the
    /// Shrinking capsule's place, or a new capsule drops, as for Remove audio. Nil, nothing
    /// written, takes Shrinking away.
    public func show(_ pressed: ResultDownscaler.Pressed?) {
        showCapsuleAction(pressed.map(ResultCapsule.init))
    }

    /// A Fit under run ended (#121): its result takes the Shrinking capsule's place, or a new
    /// capsule drops, as for a run's result. Nothing fitted takes Shrinking away. Fit under is the
    /// user's own action from a capsule, so it shows as a restore does.
    public func show(_ fit: FitResult) {
        showCapsuleAction(ResultCapsule(fit))
    }

    /// An action from the capsule ended, Fit under (#121) or Convert (#122): `content` takes the
    /// Shrinking capsule's place, or a new capsule drops, with no outcome. Nil takes Shrinking
    /// away.
    private func showCapsuleAction(_ content: ResultCapsule?) {
        shrinkingTask?.cancel()
        shrinkingTask = nil
        guard let content else {
            if isShrinking { shown = nil }
            return
        }
        shown = Shown(id: isShrinking ? shown!.id : nextID(), content: content, outcome: nil)
    }

    /// Restore Original's confirmation or message (#79), in a new capsule: no run, so no outcome.
    /// A restore is the user's own action, so it shows with "Show result capsule" off (#87).
    public func show(_ content: ResultCapsule) {
        shown = Shown(id: nextID(), content: content, outcome: nil)
    }

    /// The run is over, with or without a result: cancelled, a quiet skip, or after `show`.
    public func runEnded() {
        shrinkingTask?.cancel()
        shrinkingTask = nil
        if isShrinking { shown = nil }
    }

    /// A press of the capsule's minus button (#116) made a new result: `content` takes the shown
    /// result's place in the same capsule, which does not drop again. Nothing when no result shows,
    /// as after its time was over, or while Shrinking shows.
    public func replace(_ content: ResultCapsule) {
        guard let shown, !isShrinking else { return }
        self.shown = Shown(id: shown.id, content: content, outcome: shown.outcome)
    }

    /// The result went away: its time was over, or Undo. Shrinking stays until its run ends, so
    /// a timer left from an earlier result cannot take it away.
    public func dismiss() {
        guard !isShrinking else { return }
        shown = nil
    }

    private var isShrinking: Bool { shown?.content == .shrinking }

    private func nextID() -> Int {
        lastID += 1
        return lastID
    }
}

extension UnchangedReason {
    /// The short reason the Skipped capsule shows for an image the engine left as it is, never
    /// flattened or cut to one frame or page: "Skipped: HDR image"; or for a PDF left as it is for
    /// its attachments (#134), with how to shrink it. Nil for any other reason.
    var capsuleLabel: String? {
        switch self {
        case .hdr: "HDR image"
        case .animated: "animated image"
        case .multiPage: "multi-page image"
        case .hasAttachment: Self.attachmentText
        case .alreadyOptimal, .outOfTime, .encodeFailed, .hdrShrunk, .hdrFlattened: nil
        }
    }
}

extension SkipReason {
    /// The short reason the Skipped capsule shows: "Skipped: copied file". The status line
    /// uses the longer `summary`.
    var capsuleLabel: String {
        switch self {
        case .noImage: return "no image"
        case .unsupportedImage: return "unsupported format"
        case .multipleItems: return "multiple items"
        case .fileURL: return "copied file"
        case .noImageFiles: return "no PNG or JPEG files"
        case .folder: return "folder"
        case .notImageFile: return "not an image"
        case .fileNotAvailable: return "file not available"
        case .concealed: return "private content"
        case .transient: return "temporary content"
        case .autoGenerated: return "generated content"
        case .optimizedByScrunch: return "already optimized"
        case .alreadyShrunk: return "already shrunk"
        case .outputFolderNotFound: return "output folder not found"
        case .hasTransparency: return "has transparency"
        case .convertedFileNotWritten: return "new file not written"
        case .lossyFormatAtLossless: return "lossy format at Lossless"
        case .losslessPreset: return "lossless preset"
        case .signedPDF: return "signed PDF"
        case let .ignoredSourceApp(name): return "\(name) rule"
        }
    }
}
