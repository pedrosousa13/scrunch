import Foundation
import Synchronization
import UniformTypeIdentifiers

/// One past run that changed the clipboard: it shrank the image, or blanked an HDR image's
/// metadata at the same size (#13). Only sizes, formats, the preset, the time, which HDR
/// outcome it was and the result's score (#153); the image data lives in files named by `id`.
/// Never the source app, a window title, a file name, a path or text in the image (privacy rule
/// in docs/design/README.md). A run that wrote over a user file names its backup (#105), whose
/// bookmark to that file is kept in the `BackupStore`, not here. A run from a copied image file
/// says so (#88), but not which file.
public struct HistoryEntry: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let date: Date
    public let preset: QualityPreset
    public let originalType: ImageType
    public let originalSize: Int
    public let optimizedType: ImageType
    public let optimizedSize: Int
    /// Set when the run was an HDR image: with its metadata blanked, the same size on both
    /// sides (#13), or smaller and still HDR (#171). Nil for any other shrink, and in an index
    /// written before this field existed.
    public let hdr: HDR?
    /// The engine's SSIMULACRA2 score of the result against the original, 100 when the pixels
    /// are the same, for Compare's line (#153); for a smaller HDR image, the score of its primary
    /// image. Nil for a result the engine reports no score for (a HEIC, WebP, AVIF or TIFF, a
    /// conversion, a downscale), for an HDR image whose metadata only was blanked, and in an index
    /// written before this field existed.
    public let score: Double?
    /// The `BackupStore` backup of the user file the run wrote over, so Restore puts the original
    /// back in that file (#105). Nil for a clipboard run, and in an index written before this
    /// field existed.
    public let backup: BackupStore.ID?
    /// True when the run shrank a copied image file (#88), so Restore puts a file back even
    /// after a relaunch. A flag only: never the file's name or path. Nil for any other run, and
    /// in an index written before this field existed.
    /// Optional and private, unlike `hdr` and `backup`: nil keeps `false` out of the JSON and
    /// reads an older index as `false`; callers use `isFromCopiedFile`.
    private let copiedFile: Bool?

    /// The run shrank a copied image file (#88).
    public var isFromCopiedFile: Bool { copiedFile == true }

    /// Set when the run left the file as it is and History keeps why (#135): a **Watched
    /// folder**'s signed PDF, whose skip shows no capsule. The same size on both sides, and no
    /// backup: nothing to restore, copy or compare. Nil for every run that wrote, and in an index
    /// written before this field existed.
    public let skipped: Skip?

    /// Set when the scrunch command shrank the file in place (#256): the backup it made in its
    /// own folder, and the file's path. The app has no access to that backup or file, so Restore
    /// shows the command to run (`restoreCommand`) and changes nothing. Nil for any other run,
    /// and in an index written before this field existed.
    public let commandLine: CommandLineBackup?

    /// The scrunch command's backup of a file it shrank in place (#256).
    public struct CommandLineBackup: Codable, Equatable, Sendable {
        /// The backup's id, in the command's own folder.
        public let id: UUID
        /// The file's path as the command recorded it: resolved, with no link in its folder's
        /// path (`realpath`), the name kept.
        public let path: String

        public init(id: UUID, path: String) {
            self.id = id
            self.path = path
        }
    }

    /// Why a run left a file as it is, for History (#135).
    public enum Skip: String, Codable, Sendable {
        /// A digitally signed PDF: a shrink would make its signature invalid.
        case signedPDF

        /// The skip's reason, as the capsule and the status line know it.
        public var reason: SkipReason {
            switch self {
            case .signedPDF: .signedPDF
            }
        }
    }

    /// What an HDR run did to the image (GLOSSARY.md, "HDR image").
    public enum HDR: String, Codable, Sendable {
        /// The metadata was removed and the image is still HDR.
        case kept
        /// What made it HDR went with the metadata: it shows as SDR.
        case lost
    }

    public init(
        id: UUID, date: Date, preset: QualityPreset, originalType: ImageType, originalSize: Int, optimizedType: ImageType,
        optimizedSize: Int, score: Double? = nil, hdr: HDR? = nil, backup: BackupStore.ID? = nil,
        isFromCopiedFile: Bool = false, skipped: Skip? = nil, commandLine: CommandLineBackup? = nil
    ) {
        self.id = id
        self.date = date
        self.preset = preset
        self.originalType = originalType
        self.originalSize = originalSize
        self.optimizedType = optimizedType
        self.optimizedSize = optimizedSize
        self.score = score
        self.hdr = hdr
        self.backup = backup
        copiedFile = isFromCopiedFile ? true : nil
        self.skipped = skipped
        self.commandLine = commandLine
    }

    /// This entry with a new optimized size, after a downscale (#116), and a new type, after
    /// Convert (#122). The engine does not score a downscale, so the entry has no score.
    func withOptimizedSize(_ size: Int, type: ImageType? = nil) -> HistoryEntry {
        HistoryEntry(
            id: id, date: date, preset: preset, originalType: originalType, originalSize: originalSize,
            optimizedType: type ?? optimizedType, optimizedSize: size, hdr: hdr, backup: backup, isFromCopiedFile: isFromCopiedFile,
            skipped: skipped, commandLine: commandLine
        )
    }

    /// The image data this entry keeps on disk, for Maximum stored. A video's entry keeps none
    /// (#125), nor does a PDF's (#134): its backup counts on its own.
    public var storedSize: Int { originalType.isVideo || originalType.isPDF ? 0 : originalSize + optimizedSize }

    /// The run wrote a file, a user file in place or a new file in the output folder, and kept a
    /// record so Restore can undo the write on disk. Recent shows its Restore button for these
    /// entries only (#178). A command-line entry (#256) shows it too, for the command.
    public var restoresFile: Bool { backup != nil || commandLine != nil }

    /// What Restore of a command-line entry (#256) shows: `scrunch restore` and the file's path,
    /// quoted for the shell. Nil for any other entry.
    public var restoreCommand: String? {
        commandLine.map { "scrunch restore '\($0.path.replacingOccurrences(of: "'", with: "'\\''"))'" }
    }
}

/// History (#24): every run that shrank the clipboard, newest first, in `directory` (in the app,
/// inside its sandbox container). An index file lists the entries; each entry's original,
/// optimized image and thumbnail are files named by its id. Retention deletes files from disk,
/// never only hides them. An actor, so disk work never runs on the main actor.
public actor HistoryStore {
    private let directory: URL
    /// The backups of user files Scrunch wrote over (#105), deleted with their entries.
    private let backups: BackupStore?
    /// Where Restore writes a user file's original as a new file when the file is gone (#105).
    private let copies: ShrunkCopyStore?
    private var limits: HistoryLimits
    private let now: @Sendable () -> Date
    /// Newest first; nil until the first use reads the index.
    private var loaded: [HistoryEntry]?
    /// The last write `recordLater` started; each one waits for the one before.
    private let writes = Mutex<Task<Void, Never>?>(nil)
    /// The copied image file each entry of this session was made from (#71, #79), so Restore
    /// puts that file back. In memory only: History never stores a copied file's path (privacy
    /// rule in docs/design/README.md), so after a relaunch such an entry restores its original as
    /// a new file (#88).
    private var originalFiles: [HistoryEntry.ID: URL] = [:]
    /// The backups History did not keep (Keep history Off), by run, so the capsule's Undo still
    /// works (#105): a run still recording keeps them, and so does the run that ended last, the
    /// Undo target, until another run ends. Deleted at quit. A drop is one run with a backup for
    /// each file it wrote over (#103), so a clipboard run that ends during a drop leaves them.
    private var undoBackups: [RunID: Set<BackupStore.ID>] = [:]
    /// The runs that recorded and have not ended yet.
    private var openRuns: Set<RunID> = []
    /// Retention is Off, so `recordLater` hands out no id. Mirrors `limits.retention == .off`
    /// because `recordLater` is nonisolated and cannot read `limits`.
    private let isOff: Mutex<Bool>

    /// Cheap: reads nothing. The first use reads the index and applies retention, so retention
    /// also applies at launch.
    public init(
        directory: URL, limits: HistoryLimits, backups: BackupStore? = nil, copies: ShrunkCopyStore? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.directory = directory
        self.backups = backups
        self.copies = copies
        self.limits = limits
        self.now = now
        isOff = Mutex(limits.retention == .off)
    }

    /// Deletes, from disk, what expired since the last call, then lists every kept entry,
    /// newest first. The app calls it when History or the menu shows, and every hour.
    public func pruneAndList() -> [HistoryEntry] {
        _ = load()
        applyRetention()
        return loaded ?? []
    }

    /// The scrunch command's backups that kept entries still use (#256), once every write started
    /// so far is on disk and retention applied: the command prunes the others itself, since the
    /// app cannot reach its folder.
    public func commandLineBackups() async -> Set<UUID> {
        await finishWrites()
        return Set(pruneAndList().compactMap(\.commandLine?.id))
    }

    /// Stores a run that shrank the clipboard, or an HDR run (`hdr`), without making the caller wait for the disk, so a
    /// run's result shows at once (ADR-0002). Writes happen in order; `finishWrites` waits for them.
    /// Returns the id the entry will have, for `entry(_:)`; nil with retention Off. `originalFile`
    /// is the copied image file the run shrank, if any, and `backup` the backup of the user file
    /// it wrote over, and `run`, as for `record`.
    @discardableResult
    public nonisolated func recordLater(
        original: Data, originalType: ImageType, optimized: Data, optimizedType: ImageType, preset: QualityPreset,
        score: Double? = nil, hdr: HistoryEntry.HDR? = nil, originalFile: URL? = nil, backup: BackupStore.ID? = nil,
        run: RunID? = nil, commandLine: HistoryEntry.CommandLineBackup? = nil
    ) -> HistoryEntry.ID? {
        let off = isOff.withLock { $0 }
        // With retention Off, a run still goes to `record` when there are backups: it keeps this
        // run's backup for Undo and deletes the one kept for the run before, a clipboard run
        // included (#105).
        guard !off || backups != nil else { return nil }
        let id = UUID()
        writes.withLock { last in
            let previous = last
            last = Task {
                await previous?.value
                await self.record(
                    sizes: (original.count, optimized.count), images: (original, optimized), originalType: originalType,
                    optimizedType: optimizedType, preset: preset, score: score, hdr: hdr, originalFile: originalFile,
                    backup: backup, run: run, id: id, commandLine: commandLine
                )
            }
        }
        return off ? nil : id
    }

    /// As `recordLater`, for a shrunk MP4 or MOV (#125) or PDF (#134) of `type`: written over a
    /// user file or into the output folder with `backup`, or a copied video's shrunk copy
    /// (`originalFile`). History keeps its sizes, not copies of the files, so it has no Compare
    /// or thumbnail; Restore puts the original back from the backup, or the copied file's URL
    /// while it is there. `optimizedType` when the result is in another format: a GIF of a video
    /// (#126).
    @discardableResult
    public nonisolated func recordSizesLater(
        originalSize: Int, type: ImageType, optimizedSize: Int, optimizedType: ImageType? = nil, preset: QualityPreset,
        originalFile: URL? = nil, backup: BackupStore.ID? = nil, run: RunID? = nil
    ) -> HistoryEntry.ID? {
        let off = isOff.withLock { $0 }
        guard !off || backups != nil else { return nil }
        let id = UUID()
        writes.withLock { last in
            let previous = last
            last = Task {
                await previous?.value
                await self.record(
                    sizes: (originalSize, optimizedSize), images: nil, originalType: type,
                    optimizedType: optimizedType ?? type, preset: preset, score: nil, hdr: nil, originalFile: originalFile, backup: backup, run: run, id: id
                )
            }
        }
        return off ? nil : id
    }

    /// As `recordSizesLater`, for a file of `type` a run left as it is, and why (#135): a
    /// **Watched folder**'s signed PDF, whose skip shows no capsule. Its `size` on both sides and
    /// no backup. Nothing with retention Off.
    @discardableResult
    public nonisolated func recordSkipLater(
        size: Int, type: ImageType, preset: QualityPreset, skip: HistoryEntry.Skip, run: RunID? = nil
    ) -> HistoryEntry.ID? {
        guard !isOff.withLock({ $0 }) else { return nil }
        let id = UUID()
        writes.withLock { last in
            let previous = last
            last = Task {
                await previous?.value
                await self.record(
                    sizes: (size, size), images: nil, originalType: type, optimizedType: type, preset: preset, score: nil,
                    hdr: nil, originalFile: nil, backup: nil, run: run, id: id, skipped: skip
                )
            }
        }
        return id
    }

    /// A run of several records, a drop (#103): each of its records names it, and `endRunLater`
    /// ends it once its last file is done.
    public struct RunID: Hashable, Sendable {
        private let id = UUID()

        public init() {}
    }

    /// Ends `run` after every record started so far: it becomes the Undo target, and the backups
    /// kept for the run that ended before it go.
    public nonisolated func endRunLater(_ run: RunID) {
        guard !isOff.withLock({ $0 }) || backups != nil else { return }
        writes.withLock { last in
            let previous = last
            last = Task {
                await previous?.value
                await self.endRun(run)
            }
        }
    }

    private func endRun(_ run: RunID) {
        openRuns.remove(run)
        undoBackups = undoBackups.filter { $0.key == run || openRuns.contains($0.key) }
        deleteUnnamedBackups()
    }

    /// Returns once every write `recordLater` started so far is on disk.
    public nonisolated func finishWrites() async {
        await writes.withLock { $0 }?.value
    }

    /// The entry `recordLater` returned `id` for, once its write is on disk; nil when it is not in
    /// History: never written, deleted, cleared or pruned. Deletes nothing: only a prune does.
    public nonisolated func entry(_ id: HistoryEntry.ID) async -> HistoryEntry? {
        await finishWrites()
        return await listed(id)
    }

    private func listed(_ id: HistoryEntry.ID) -> HistoryEntry? {
        load().first { $0.id == id }
    }

    /// Stores a run that shrank the clipboard, or an HDR run (`hdr`). With retention Off, writes nothing and returns nil.
    /// `score` is the engine's score of `optimized` (#153), nil when it has none.
    /// `originalFile` is the copied image file the run shrank (#71), kept in memory only, for
    /// Restore. `backup` is the backup of the user file the run wrote over (#105): it goes with
    /// the entry, or, when no entry is kept, once a later run ends, or at quit. `run` is the run
    /// of several records this one is part of, a drop (#103); nil for a run of this record only,
    /// which ends with it.
    @discardableResult
    public func record(
        original: Data, originalType: ImageType, optimized: Data, optimizedType: ImageType, preset: QualityPreset,
        score: Double? = nil, hdr: HistoryEntry.HDR? = nil, originalFile: URL? = nil, backup: BackupStore.ID? = nil,
        run: RunID? = nil, id: HistoryEntry.ID = UUID()
    ) -> HistoryEntry? {
        record(
            sizes: (original.count, optimized.count), images: (original, optimized), originalType: originalType,
            optimizedType: optimizedType, preset: preset, score: score, hdr: hdr, originalFile: originalFile, backup: backup,
            run: run, id: id
        )
    }

    /// `record`, with the images to keep, or none for a video (#125) or a PDF (#134), which keeps
    /// only `sizes`.
    @discardableResult
    private func record(
        sizes: (original: Int, optimized: Int), images: (original: Data, optimized: Data)?, originalType: ImageType,
        optimizedType: ImageType, preset: QualityPreset, score: Double?, hdr: HistoryEntry.HDR?, originalFile: URL?,
        backup: BackupStore.ID?, run: RunID?, id: HistoryEntry.ID, skipped: HistoryEntry.Skip? = nil,
        commandLine: HistoryEntry.CommandLineBackup? = nil
    ) -> HistoryEntry? {
        let entry = insert(
            sizes: sizes, images: images, originalType: originalType, optimizedType: optimizedType, preset: preset,
            score: score, hdr: hdr, originalFile: originalFile, backup: backup, id: id, skipped: skipped,
            commandLine: commandLine
        )
        if let backup { backups?.claim(backup) }
        let runID = run ?? RunID()
        openRuns.insert(runID)
        if entry == nil, let backup { undoBackups[runID, default: []].insert(backup) }
        if run == nil { endRun(runID) } else { deleteUnnamedBackups() }
        return entry
    }

    private func insert(
        sizes: (original: Int, optimized: Int), images: (original: Data, optimized: Data)?, originalType: ImageType,
        optimizedType: ImageType, preset: QualityPreset, score: Double?, hdr: HistoryEntry.HDR?, originalFile: URL?,
        backup: BackupStore.ID?, id: HistoryEntry.ID, skipped: HistoryEntry.Skip?, commandLine: HistoryEntry.CommandLineBackup?
    ) -> HistoryEntry? {
        var entries = load()
        guard limits.retention != .off else { return nil }
        let entry = HistoryEntry(
            id: id, date: now(), preset: preset, originalType: originalType, originalSize: sizes.original,
            optimizedType: optimizedType, optimizedSize: sizes.optimized, score: score, hdr: hdr, backup: backup,
            isFromCopiedFile: originalFile != nil, skipped: skipped, commandLine: commandLine
        )
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if let images {
                try images.original.write(to: file(entry.id, .original), options: .atomic)
                try images.optimized.write(to: file(entry.id, .optimized), options: .atomic)
            }
        } catch {
            remove(entry.id)
            return nil
        }
        let before = entries
        entries.insert(entry, at: 0)
        loaded = entries
        do {
            try save()
        } catch {
            // No index names the files, so they would never be deleted: record nothing.
            loaded = before
            remove(entry.id)
            return nil
        }
        applyRetention()
        guard loaded?.contains(entry) == true else { return nil }
        originalFiles[entry.id] = originalFile
        return entry
    }

    /// The capsule's minus button wrote `optimized` in place of the entry's result (#116): the
    /// entry keeps its id, date and original, and gets the new result, its size and, once made
    /// again, its thumbnail; and `type`, the result's type after Convert (#122). Nothing when the
    /// entry is not in History.
    public func replaceOptimized(of id: HistoryEntry.ID, with optimized: Data, type: ImageType? = nil) {
        var entries = load()
        guard let index = entries.firstIndex(where: { $0.id == id }),
              (try? optimized.write(to: file(id, .optimized), options: .atomic)) != nil else { return }
        try? FileManager.default.removeItem(at: file(id, .thumbnail))
        entries[index] = entries[index].withOptimizedSize(optimized.count, type: type)
        loaded = entries
        try? save()
        applyRetention()
    }

    /// Convert to GIF (#126) wrote a GIF of `size` bytes in place of a video entry's result,
    /// which keeps no image data: the entry gets the new size and `type`. Nothing when the entry
    /// is not in History.
    public func replaceOptimizedSize(of id: HistoryEntry.ID, with size: Int, type: ImageType) {
        var entries = load()
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index] = entries[index].withOptimizedSize(size, type: type)
        loaded = entries
        try? save()
        applyRetention()
    }

    /// Settings > Advanced changed: applies the new limits at once, deleting what they drop.
    /// Returns the entries kept.
    @discardableResult
    public func apply(_ limits: HistoryLimits) -> [HistoryEntry] {
        self.limits = limits
        isOff.withLock { $0 = limits.retention == .off }
        return pruneAndList()
    }

    /// History > Delete: the entry and its files. Returns the entries kept.
    @discardableResult
    public func delete(_ entry: HistoryEntry) -> [HistoryEntry] {
        var entries = load()
        entries.removeAll { $0.id == entry.id }
        loaded = entries
        originalFiles[entry.id] = nil
        try? save()
        remove(entry.id)
        if let backup = entry.backup { backups?.delete(backup) }
        return entries
    }

    /// History > Clear History: every entry, and the whole directory with them. Returns the
    /// entries kept: none.
    @discardableResult
    public func clear() -> [HistoryEntry] {
        loaded = []
        originalFiles = [:]
        try? FileManager.default.removeItem(at: directory)
        deleteUnnamedBackups()
        return []
    }

    /// Scrunch quits: with Keep history Off, the backup kept for Undo goes (#105). Synchronous,
    /// so it is done before the process exits.
    public nonisolated func quit() {
        guard isOff.withLock({ $0 }) else { return }
        backups?.deleteAll()
    }

    public func originalData(of entry: HistoryEntry) -> Data? {
        try? Data(contentsOf: file(entry.id, .original))
    }

    public func optimizedData(of entry: HistoryEntry) -> Data? {
        try? Data(contentsOf: file(entry.id, .optimized))
    }

    /// The entry's thumbnail, for History and Recent rows. The first time, `decode` turns the
    /// optimized image into pixels (in the app, `Engine.decode`, in the decoder helper) and the
    /// scaled-down result is kept on disk next to the entry. Nil when the entry is gone or its
    /// image cannot be decoded.
    public func thumbnail(of entry: HistoryEntry, decode: @Sendable (Data) async throws -> DecodedImage) async -> DecodedImage? {
        let url = file(entry.id, .thumbnail)
        if let data = try? Data(contentsOf: url), let thumbnail = Thumbnail.decode(data) { return thumbnail }
        guard let optimized = optimizedData(of: entry), let pixels = try? await decode(optimized),
              let thumbnail = await Self.shrink(pixels) else { return nil }
        // The entry may have gone while the helper decoded it; then nothing is written.
        if load().contains(where: { $0.id == entry.id }) {
            try? Thumbnail.encode(thumbnail).write(to: url, options: .atomic)
        }
        return thumbnail
    }

    /// Scales the full image down off this actor, so a slow thumbnail never holds up `record`
    /// or another row.
    @concurrent private nonisolated static func shrink(_ pixels: DecodedImage) async -> DecodedImage? {
        Thumbnail.make(from: pixels)
    }

    /// What Restore did (#79), for the app to say so.
    public enum RestoreResult: Equatable, Sendable {
        /// The original is on the clipboard.
        case restored
        /// The original is back in the user file the run wrote over (#105); or, for a shrunk file
        /// written in the output folder (#109), that file is deleted: the original never changed.
        case restoredInFile
        /// The shrunk file written in the output folder (#109) changed since Scrunch wrote it, or
        /// was moved, so it was kept: it is the user's now. The original never changed.
        case restoredCopyKept
        /// Deleting the shrunk file written in the output folder (#109) failed: it is still
        /// there. The original never changed.
        case copyNotDeleted
        /// Undo of several shrunk files written in the output folder (#109): `count` of them
        /// could not be deleted and are still there; the rest were deleted or kept. The originals
        /// never changed.
        case copiesNotDeleted(count: Int)
        /// The user file the run wrote over is moved or gone: its original is on the clipboard as
        /// a new file (#105).
        case restoredAsNewFile
        /// Writing the original back into the user file failed, maybe part way: its original is
        /// on the clipboard as a new file (#105).
        case fileNotWritten
        /// The user file changed since Scrunch wrote it, so it was left as it is: its original
        /// is on the clipboard as a new file (#105).
        case fileChanged
        /// The backup of the user file the run wrote over is gone, so the file was left as it
        /// is: History's copy of the original is on the clipboard as a new file (#105).
        case backupMissing
        /// Undo of several user files, a drop (#103), not every one back in its file: `inFile`
        /// got their originals back; the originals of `onClipboard` others went on the clipboard
        /// together, as new files; the originals of `lost` others could not be put back (#169):
        /// their backups are gone, or the clipboard changed while they were written.
        case restoredFiles(inFile: Int, onClipboard: Int, lost: Int)
        /// The original is gone from disk: nothing was written.
        case originalMissing
        /// The clipboard changed while Restore wrote: nothing was written.
        case clipboardChanged
        /// A command-line entry (#256): the app cannot reach the scrunch command's backup, so
        /// nothing was written; the user runs this command, `HistoryEntry.restoreCommand`.
        case restoreWithCommand(String)

        /// Nothing was written: no original could be saved as a new file, and a video's bytes
        /// never go on the clipboard (#125).
        var isNotWritten: Bool {
            if case .restoredFiles(0, 0, _) = self { return true }
            return false
        }

        /// The original went on the clipboard as a new file, a shrunk copy (#105).
        public var putsNewFile: Bool {
            if case let .restoredFiles(_, onClipboard, _) = self { return onClipboard > 0 }
            return [.restoredAsNewFile, .fileNotWritten, .fileChanged, .backupMissing].contains(self)
        }
    }

    /// A run that wrote over a user file (#103, #108, #109): its backup, and the type of the
    /// original, for the capsule's Undo.
    public struct UserFileRun: Equatable, Sendable {
        public let backup: BackupStore.ID
        public let originalType: ImageType

        public init(backup: BackupStore.ID, originalType: ImageType) {
            self.backup = backup
            self.originalType = originalType
        }
    }

    /// The capsule's Undo: a run that wrote over user files puts each original back in its file
    /// (#105), every file of a drop (#103); any other run, with no `runs`, puts it back on the
    /// clipboard with `restoreClipboard` (#79), which says whether it wrote. Over several files,
    /// the originals that cannot go back in their files go on the clipboard together, as new
    /// files, in one write; the result is `.restoredInFile` when every file got its original
    /// back, else `.restoredFiles` with how many went each way, lost ones too (#169); when every
    /// file is lost, the one-file result for that case. Over several shrunk files in the
    /// output folder (#109), `.copiesNotDeleted` says how many could not be deleted.
    /// `keepFileAttributes` is "Keep file dates and tags" (#110), as `BackupStore.restore` takes
    /// it.
    public func undo(
        _ runs: [UserFileRun], keepFileAttributes: Bool, to pasteboard: any Pasteboard,
        orElse restoreClipboard: @Sendable () async -> Bool
    ) async -> RestoreResult {
        guard !runs.isEmpty else { return await restoreClipboard() ? .restored : .clipboardChanged }
        if runs.count == 1 {
            return await restore(
                backup: runs[0].backup, originalType: runs[0].originalType, keepFileAttributes: keepFileAttributes, to: pasteboard
            )
        }
        var (inFile, lost) = (0, 0)
        var (copiesKept, copiesNotDeleted) = (0, 0)
        var originals: [(data: Data, type: ImageType)] = []
        for run in runs {
            switch backups?.restore(run.backup, keepFileAttributes: keepFileAttributes) {
            case .restored: inFile += 1
            case .copyKept:
                inFile += 1
                copiesKept += 1
            case .copyNotDeleted: copiesNotDeleted += 1
            case let .fileGone(data), let .fileChanged(data), let .writeFailed(data): originals.append((data, run.originalType))
            case .backupMissing, nil: lost += 1
            }
        }
        // The files of one drop all went one way: in place, or in the output folder (#109).
        if copiesNotDeleted > 0, originals.isEmpty { return .copiesNotDeleted(count: copiesNotDeleted) }
        if inFile == runs.count { return copiesKept > 0 ? .restoredCopyKept : .restoredInFile }
        if originals.isEmpty { return inFile == 0 ? .originalMissing : .restoredFiles(inFile: inFile, onClipboard: 0, lost: lost) }
        switch await writeNewFiles(originals, to: pasteboard) {
        case .clipboardChanged:
            if inFile == 0 { return .clipboardChanged }
            return .restoredFiles(inFile: inFile, onClipboard: 0, lost: lost + originals.count)
        case let .restoredFiles(0, 0, notWritten):
            return .restoredFiles(inFile: inFile, onClipboard: 0, lost: lost + notWritten)
        default:
            return .restoredFiles(inFile: inFile, onClipboard: originals.count, lost: lost)
        }
    }

    /// History > Restore, Recent > Restore and Compare > Restore Original: the entry's original
    /// goes on the clipboard, with Scrunch's marker type so automatic mode does not shrink it
    /// again. An entry made from a copied image file this session puts that file's URL back, as
    /// the menu's Restore Original does (#71, #79); when the file is gone, or after a relaunch,
    /// its original goes back as a new file, "Original.png", rebuilt from History's copy (#88).
    /// An entry from a user file Scrunch wrote over goes back in that file (#105), with
    /// `keepFileAttributes` ("Keep file dates and tags", #110). An entry of the scrunch command
    /// (#256) changes nothing: its Restore is the command's.
    public func copyOriginal(of entry: HistoryEntry, keepFileAttributes: Bool, to pasteboard: any Pasteboard) async -> RestoreResult {
        if let command = entry.restoreCommand { return .restoreWithCommand(command) }
        if let backup = entry.backup, backups != nil {
            return await restore(
                backup: backup, originalType: entry.originalType, keepFileAttributes: keepFileAttributes,
                orElse: originalData(of: entry), to: pasteboard
            )
        }
        if let file = originalFiles[entry.id], FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) {
            let item = [PasteboardEntry(type: UTType.fileURL.identifier, data: Data(file.absoluteString.utf8))]
            return await write([item], to: pasteboard) ? .restored : .clipboardChanged
        }
        guard let data = originalData(of: entry) else { return .originalMissing }
        if entry.isFromCopiedFile { return await writeNewFile(data, type: entry.originalType, to: pasteboard) }
        return await write(data, type: entry.originalType, to: pasteboard) ? .restored : .clipboardChanged
    }

    /// The capsule's Undo of a run that wrote over a user file, also with Keep history Off (#105):
    /// the backup's original goes back in the file; when the file is moved or gone, on the
    /// clipboard as a new file. `keepFileAttributes` is "Keep file dates and tags" (#110).
    public func restore(
        backup: BackupStore.ID, originalType: ImageType, keepFileAttributes: Bool, to pasteboard: any Pasteboard
    ) async -> RestoreResult {
        await restore(backup: backup, originalType: originalType, keepFileAttributes: keepFileAttributes, orElse: nil, to: pasteboard)
    }

    /// `original` is History's copy of the original, for when the backup itself is gone.
    private func restore(
        backup: BackupStore.ID, originalType: ImageType, keepFileAttributes: Bool, orElse original: Data?,
        to pasteboard: any Pasteboard
    ) async -> RestoreResult {
        switch backups?.restore(backup, keepFileAttributes: keepFileAttributes) {
        case .restored:
            return .restoredInFile
        case .copyKept:
            return .restoredCopyKept
        case .copyNotDeleted:
            return .copyNotDeleted
        case let .fileGone(data):
            return await writeNewFile(data, type: originalType, to: pasteboard)
        case let .fileChanged(data):
            let result = await writeNewFile(data, type: originalType, to: pasteboard)
            return result == .clipboardChanged || result.isNotWritten ? result : .fileChanged
        case let .writeFailed(data):
            let result = await writeNewFile(data, type: originalType, to: pasteboard)
            return result == .clipboardChanged || result.isNotWritten ? result : .fileNotWritten
        case .backupMissing, nil:
            guard let original else { return .originalMissing }
            let result = await writeNewFile(original, type: originalType, to: pasteboard)
            return result == .clipboardChanged || result.isNotWritten ? result : .backupMissing
        }
    }

    /// The original as a new file, "Original.png", in the shrunk copies' folder, which
    /// `ShrunkCopyStore` cleans up. Without that folder, the image itself.
    private func writeNewFile(_ data: Data, type: ImageType, to pasteboard: any Pasteboard) async -> RestoreResult {
        await writeNewFiles([(data, type)], to: pasteboard)
    }

    /// Each original as a new file, as `writeNewFile`, all on the clipboard in one write, one item
    /// each. When a file cannot be saved, the images themselves; but a video's bytes never go on
    /// the clipboard (#125): with a video among the originals, nothing is written, and the
    /// result is `.restoredFiles` with every original lost.
    private func writeNewFiles(_ originals: [(data: Data, type: ImageType)], to pasteboard: any Pasteboard) async -> RestoreResult {
        var files: [URL] = []
        for original in originals {
            let name = "Original.\(UTType(original.type.rawValue)?.preferredFilenameExtension ?? "image")"
            guard let file = try? copies?.save(original.data, named: name) else { break }
            files.append(file)
        }
        guard let copies, files.count == originals.count else {
            files.forEach { copies?.discard($0) }
            if originals.contains(where: { $0.type.isVideo }) {
                return .restoredFiles(inFile: 0, onClipboard: 0, lost: originals.count)
            }
            let items = originals.map { [PasteboardEntry(type: $0.type.rawValue, data: $0.data)] }
            return await write(items, to: pasteboard) ? .restored : .clipboardChanged
        }
        let items = files.map { [PasteboardEntry(type: UTType.fileURL.identifier, data: Data($0.absoluteString.utf8))] }
        guard let changeCount = await pasteboard.writeContents(items, ifChangeCountIs: await pasteboard.changeCount) else {
            files.forEach(copies.discard)
            return .clipboardChanged
        }
        copies.commit(files, wroteAt: changeCount)
        return .restoredAsNewFile
    }

    /// History > Copy Again and Recent > Copy: the entry's optimized image goes on the clipboard,
    /// with Scrunch's marker type, so Scrunch does not shrink it again.
    public func copyOptimized(of entry: HistoryEntry, to pasteboard: any Pasteboard) async -> Bool {
        guard let data = optimizedData(of: entry) else { return false }
        return await write(data, type: entry.optimizedType, to: pasteboard)
    }

    private func write(_ data: Data, type: ImageType, to pasteboard: any Pasteboard) async -> Bool {
        await write([[PasteboardEntry(type: type.rawValue, data: data)]], to: pasteboard)
    }

    private func write(_ items: [[PasteboardEntry]], to pasteboard: any Pasteboard) async -> Bool {
        await pasteboard.writeContents(items, ifChangeCountIs: await pasteboard.changeCount) != nil
    }

    // MARK: - Disk

    private enum Part: String, CaseIterable {
        case original, optimized, thumbnail
    }

    private var indexFile: URL { directory.appending(path: "index.json") }

    private func file(_ id: UUID, _ part: Part) -> URL {
        directory.appending(path: "\(id.uuidString).\(part.rawValue)")
    }

    private func load() -> [HistoryEntry] {
        if let loaded { return loaded }
        let data = try? Data(contentsOf: indexFile)
        loaded = data.flatMap { try? JSONDecoder().decode([LenientEntry].self, from: $0) }?.compactMap(\.value) ?? []
        applyRetention()
        return loaded ?? []
    }

    /// Drops entries older than the retention allows, then the oldest while over the maximum
    /// size (thumbnails count), and deletes their files. Then deletes every file no kept entry
    /// names, so nothing outlives the index, even an index that cannot be read. With Off,
    /// deletes the whole directory.
    private func applyRetention() {
        guard var entries = loaded else { return }
        guard limits.retention != .off else {
            try? FileManager.default.removeItem(at: directory)
            loaded = []
            originalFiles = [:]
            deleteUnnamedBackups()
            return
        }
        let before = entries
        if let maximumAge = limits.retention.maximumAge {
            let oldest = now().addingTimeInterval(-maximumAge)
            entries.removeAll { $0.date < oldest }
        }
        var total = entries.reduce(0) { $0 + diskSize($1) }
        while total > limits.maximumSize, let last = entries.popLast() {
            total -= diskSize(last)
        }
        loaded = entries
        if entries != before {
            let kept = Set(entries.map(\.id))
            originalFiles = originalFiles.filter { kept.contains($0.key) }
            try? save()
        }
        deleteUnnamedFiles(keeping: Set(entries.map { $0.id.uuidString }))
        deleteUnnamedBackups()
    }

    /// Deletes every backup that no kept entry names and that is not kept for Undo (#105).
    /// A backup not yet recorded is pending in the store and stays.
    private func deleteUnnamedBackups() {
        let named = (loaded ?? []).compactMap(\.backup)
        backups?.deleteAll(keeping: undoBackups.values.reduce(Set(named)) { $0.union($1) })
    }

    /// The entry's images, once made its thumbnail, and its backup's original (#105).
    private func diskSize(_ entry: HistoryEntry) -> Int {
        let thumbnail = try? FileManager.default.attributesOfItem(atPath: file(entry.id, .thumbnail).path)[.size] as? Int
        let backup = entry.backup.flatMap { backups?.size(of: $0) } ?? 0
        return entry.storedSize + (thumbnail ?? 0) + backup
    }

    /// Deletes every file in the directory except the index and the files of `kept` ids.
    private func deleteUnnamedFiles(keeping kept: Set<String>) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where name != indexFile.lastPathComponent {
            let id = name.split(separator: ".", maxSplits: 1).first.map(String.init) ?? name
            if !kept.contains(id) { try? FileManager.default.removeItem(at: directory.appending(path: name)) }
        }
    }

    /// One entry of the index, or nil when it does not decode: an entry of a type this version
    /// does not know, as a later version may write (#161), is left out, and the others are kept.
    private struct LenientEntry: Decodable {
        let value: HistoryEntry?

        init(from decoder: any Decoder) throws {
            value = try? HistoryEntry(from: decoder)
        }
    }

    private func save() throws {
        guard let entries = loaded else { return }
        let data = try JSONEncoder().encode(entries)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: indexFile, options: .atomic)
    }

    private func remove(_ id: UUID) {
        for part in Part.allCases { try? FileManager.default.removeItem(at: file(id, part)) }
    }
}
