import Foundation
import ScrunchCore
import ScrunchServiceProtocol
import Synchronization
import Testing

/// History's side of the backups of user files Scrunch writes over (#105): Restore puts the
/// original back in the file, and each backup goes when its entry goes.
@Suite struct HistoryBackupTests {
    private let date = TestDate()
    private let original = Data(repeating: 7, count: 1_000)
    private let shrunk = Data(repeating: 3, count: 200)

    /// History, backups and shrunk copies in `folder`, as the app keeps them in its container.
    private struct Stores {
        let folder: URL
        let backups: BackupStore
        let copies: ShrunkCopyStore

        init(_ folder: URL, access: any BackupFileAccess = SecurityScopedFileAccess()) {
            self.folder = folder
            backups = BackupStore(directory: folder.appending(path: "Backups"), access: access)
            copies = ShrunkCopyStore(directory: folder.appending(path: "Copies"))
        }

        var backupFolders: Set<String> { Set(folders(in: backups.directory)) }
    }

    private func history(
        _ stores: Stores, retention: HistoryRetention = .sevenDays, maximumSize: Int = 500_000_000
    ) -> HistoryStore {
        HistoryStore(
            directory: stores.folder.appending(path: "History"), limits: HistoryLimits(retention: retention, maximumSize: maximumSize),
            backups: stores.backups, copies: stores.copies
        ) { [date] in date.now }
    }

    /// What #103, #108 and #109 do: back the file up and write the shrunk bytes over it in
    /// place, then record the run. Returns the file and the backup.
    private func shrinkInPlace(in stores: Stores, name: String = "Photo.png") throws -> (file: URL, backup: BackupStore.ID) {
        let file = stores.folder.appending(path: name)
        if !FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) { try original.write(to: file) }
        let backup = try stores.backups.backUp(file) { [shrunk] file in
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: shrunk)
            try handle.close()
        }
        return (file, backup)
    }

    @discardableResult
    private func record(_ history: HistoryStore, backup: BackupStore.ID?) async -> HistoryEntry? {
        await history.record(
            original: original, originalType: .png, optimized: shrunk, optimizedType: .png, preset: .balanced, backup: backup
        )
    }

    /// A command-line entry (#256): the backup is the scrunch command's, which the app cannot
    /// reach. Restore shows the command to run, with the path quoted for the shell, and changes
    /// neither the file nor the clipboard.
    @Test func restoreOfACommandLineEntryShowsTheCommandAndChangesNothing() async throws {
        try await withTemporaryFolder { folder in
            let stores = Stores(folder)
            let history = history(stores)
            let file = folder.appending(path: "Pedro's Photo.png")
            try shrunk.write(to: file)
            let path = file.path(percentEncoded: false)
            let id = try #require(history.recordLater(
                original: original, originalType: .png, optimized: shrunk, optimizedType: .png, preset: .balanced,
                commandLine: HistoryEntry.CommandLineBackup(id: UUID(), path: path)
            ))
            let entry = try #require(await history.entry(id))
            let pasteboard = FakePasteboard(png: Fixture.minimal)

            let result = await history.copyOriginal(of: entry, to: pasteboard)

            let quoted = path.replacingOccurrences(of: "'", with: "'\\''")
            #expect(result == .restoreWithCommand("scrunch restore '\(quoted)'"))
            #expect(entry.restoreCommand == "scrunch restore '\(quoted)'")
            #expect(entry.restoresFile)
            #expect(await pasteboard.writeCount == 0)
            #expect(try Data(contentsOf: file) == shrunk)
        }
    }

    /// The scrunch command prunes its own backups (#256): History says which ones its kept
    /// entries use, and a deleted entry's backup is no longer among them.
    @Test func historySaysWhichCommandLineBackupsItUses() async throws {
        try await withTemporaryFolder { folder in
            let history = history(Stores(folder))
            let (kept, deleted) = (UUID(), UUID())
            for backup in [kept, deleted] {
                history.recordLater(
                    original: original, originalType: .png, optimized: shrunk, optimizedType: .png, preset: .balanced,
                    commandLine: HistoryEntry.CommandLineBackup(id: backup, path: "/tmp/\(backup).png")
                )
            }
            #expect(await history.commandLineBackups() == [kept, deleted])

            let entry = try #require(await history.pruneAndList().first { $0.commandLine?.id == deleted })
            _ = await history.delete(entry)

            #expect(await history.commandLineBackups() == [kept])
        }
    }

    @Test func afterARelaunchRestorePutsTheOriginalBackInTheSameFile() async throws {
        try await withTemporaryFolder { folder in
            let stores = Stores(folder)
            let (file, backup) = try shrinkInPlace(in: stores)
            let before = try #require(inode(of: file))
            let entry = try #require(await record(history(stores), backup: backup))
            let pasteboard = FakePasteboard(png: Fixture.minimal)

            let relaunched = history(Stores(folder))

            #expect(await relaunched.copyOriginal(of: entry, to: pasteboard) == .restoredInFile)
            #expect(try Data(contentsOf: file) == original)
            #expect(inode(of: file) == before)
            #expect(await pasteboard.writeCount == 0)
        }
    }

    /// The file was moved or deleted since: the original goes on the clipboard as a new file, so
    /// pasting into Finder makes it, and the moved file is left as it is.
    @Test(arguments: ["moved", "deleted"])
    func restoreOfAFileThatIsGonePutsTheOriginalOnTheClipboardAsANewFile(_ change: String) async throws {
        try await withTemporaryFolder { folder in
            let stores = Stores(folder)
            let (file, backup) = try shrinkInPlace(in: stores)
            let entry = try #require(await record(history(stores), backup: backup))
            if change == "moved" {
                try FileManager.default.moveItem(at: file, to: folder.appending(path: "Moved.png"))
            } else {
                try FileManager.default.removeItem(at: file)
            }
            let pasteboard = FakePasteboard(png: Fixture.minimal)

            #expect(await history(stores).copyOriginal(of: entry, to: pasteboard) == .restoredAsNewFile)

            let item = try #require(await pasteboard.contents?.first)
            let url = try #require(item.first.flatMap { URL(string: String(decoding: $0.data, as: UTF8.self)) })
            #expect(item.map(\.type) == ["public.file-url", ClipboardPolicy.markerType])
            #expect(url.lastPathComponent == "Original.png")
            #expect(try Data(contentsOf: url) == original)
            // A restored original is not a file Scrunch shrank, so it carries no mark (#115).
            #expect(!ShrunkMark.isMarked(url))
            #expect(url.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.pathComponents
                == stores.copies.directory.standardizedFileURL.pathComponents)
            if change == "moved" { #expect(try Data(contentsOf: folder.appending(path: "Moved.png")) == shrunk) }
        }
    }

    /// Writing into the file failed part way: the original goes on the clipboard as a new file,
    /// and Restore says it could not write the file, not that the file is gone.
    @Test func restoreThatCannotWriteTheFilePutsTheOriginalOnTheClipboardAndSaysSo() async throws {
        try await withTemporaryFolder { folder in
            let stores = Stores(folder, access: FailingWriteAccess())
            let entry = try #require(await record(history(stores), backup: try shrinkInPlace(in: stores).backup))
            let pasteboard = FakePasteboard(png: Fixture.minimal)

            #expect(await history(stores).copyOriginal(of: entry, to: pasteboard) == .fileNotWritten)

            let item = try #require(await pasteboard.contents?.first)
            let url = try #require(item.first.flatMap { URL(string: String(decoding: $0.data, as: UTF8.self)) })
            #expect(try Data(contentsOf: url) == original)
            #expect(stores.backupFolders == [entry.backup!.uuidString])
        }
    }

    /// The user changed the file after Scrunch wrote it: Restore keeps the change and puts the
    /// original on the clipboard as a new file.
    @Test func restoreOfAFileChangedSinceKeepsTheChangeAndPutsTheOriginalOnTheClipboard() async throws {
        try await withTemporaryFolder { folder in
            let stores = Stores(folder)
            let (file, backup) = try shrinkInPlace(in: stores)
            let entry = try #require(await record(history(stores), backup: backup))
            let edited = Data(repeating: 9, count: 300)
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: edited)
            try handle.close()
            let pasteboard = FakePasteboard(png: Fixture.minimal)

            #expect(await history(stores).copyOriginal(of: entry, to: pasteboard) == .fileChanged)

            #expect(try Data(contentsOf: file) == edited)
            let item = try #require(await pasteboard.contents?.first)
            let url = try #require(item.first.flatMap { URL(string: String(decoding: $0.data, as: UTF8.self)) })
            #expect(url.lastPathComponent == "Original.png")
            #expect(try Data(contentsOf: url) == original)
        }
    }

    /// The backup itself is gone: History's copy of the original goes on the clipboard as a new
    /// file, the file is left as it is, and Restore says the backup is gone, not the file.
    @Test func restoreWithTheBackupGonePutsHistorysOriginalOnTheClipboardAndSaysSo() async throws {
        try await withTemporaryFolder { folder in
            let stores = Stores(folder)
            let (file, backup) = try shrinkInPlace(in: stores)
            let entry = try #require(await record(history(stores), backup: backup))
            stores.backups.delete(backup)
            let pasteboard = FakePasteboard(png: Fixture.minimal)

            let result = await history(stores).copyOriginal(of: entry, to: pasteboard)

            #expect(result == .backupMissing)
            #expect(result.putsNewFile)
            #expect(try Data(contentsOf: file) == shrunk)
            let item = try #require(await pasteboard.contents?.first)
            let url = try #require(item.first.flatMap { URL(string: String(decoding: $0.data, as: UTF8.self)) })
            #expect(url.lastPathComponent == "Original.png")
            #expect(try Data(contentsOf: url) == original)
        }
    }

    // MARK: - The capsule's Undo

    /// Undo of a run that wrote over a user file puts the original back in that file, not on the
    /// clipboard.
    @Test func undoOfAUserFileRunRestoresTheFile() async throws {
        try await withTemporaryFolder { folder in
            let stores = Stores(folder)
            let history = history(stores)
            let (file, backup) = try shrinkInPlace(in: stores)
            await record(history, backup: backup)
            let pasteboard = FakePasteboard(png: Fixture.minimal)
            let clipboardRestores = Mutex(0)

            let result = await history.undo([HistoryStore.UserFileRun(backup: backup, originalType: .png)], to: pasteboard) {
                clipboardRestores.withLock { $0 += 1 }
                return true
            }

            #expect(result == .restoredInFile)
            #expect(clipboardRestores.withLock { $0 } == 0)
            #expect(try Data(contentsOf: file) == original)
        }
    }

    /// Undo of a clipboard run puts the original back on the clipboard, as before #105.
    @Test(arguments: [true, false])
    func undoOfAClipboardRunRestoresTheClipboard(_ restored: Bool) async throws {
        await withTemporaryFolder { folder in
            let history = history(Stores(folder))
            let clipboardRestores = Mutex(0)

            let result = await history.undo([], to: FakePasteboard(png: Fixture.minimal)) {
                clipboardRestores.withLock { $0 += 1 }
                return restored
            }

            #expect(result == (restored ? .restored : .clipboardChanged))
            #expect(clipboardRestores.withLock { $0 } == 1)
        }
    }

    /// Undo of a drop of 3 files (#169) where one backup is gone: the other two get their
    /// originals back, and the result counts the third as lost, not as nothing.
    @Test func undoOfSeveralFilesCountsAFileWhoseBackupIsGoneAsLost() async throws {
        try await withTemporaryFolder { folder in
            let stores = Stores(folder)
            let history = history(stores)
            let shrunkFiles = try ["A.png", "B.png", "C.png"].map { try shrinkInPlace(in: stores, name: $0) }
            stores.backups.delete(shrunkFiles[1].backup)
            let runs = shrunkFiles.map { HistoryStore.UserFileRun(backup: $0.backup, originalType: .png) }
            let pasteboard = FakePasteboard(png: Fixture.minimal)

            let result = await history.undo(runs, to: pasteboard) { false }

            #expect(result == .restoredFiles(inFile: 2, onClipboard: 0, lost: 1))
            #expect(!result.putsNewFile)
            #expect(try shrunkFiles.map { try Data(contentsOf: $0.file) } == [original, shrunk, original])
            #expect(await pasteboard.writeCount == 0)
        }
    }

    /// Undo of a drop (#169) where the clipboard changes while the originals that cannot go back
    /// in their files are written: those originals are lost, not "0 on the clipboard".
    @Test func undoOfSeveralFilesCountsOriginalsTheClipboardDidNotTakeAsLost() async throws {
        try await withTemporaryFolder { folder in
            let stores = Stores(folder)
            let history = history(stores)
            let shrunkFiles = try ["A.png", "B.png", "C.png"].map { try shrinkInPlace(in: stores, name: $0) }
            try FileManager.default.removeItem(at: shrunkFiles[0].file)
            try FileManager.default.removeItem(at: shrunkFiles[1].file)
            let runs = shrunkFiles.map { HistoryStore.UserFileRun(backup: $0.backup, originalType: .png) }
            let pasteboard = FakePasteboard(png: Fixture.minimal)
            await pasteboard.copyBeforeContentsWrite(Fixture.compressible)

            let result = await history.undo(runs, to: pasteboard) { false }

            #expect(result == .restoredFiles(inFile: 1, onClipboard: 0, lost: 2))
            #expect(!result.putsNewFile)
            #expect(try Data(contentsOf: shrunkFiles[2].file) == original)
            #expect(await pasteboard.png == Fixture.compressible)
        }
    }

    /// Undo of a drop (#169) where both the clipboard and the backups lose files: each is lost,
    /// and the files that went on the clipboard are counted too.
    @Test func undoOfSeveralFilesCountsEachWayAFileWent() async throws {
        try await withTemporaryFolder { folder in
            let stores = Stores(folder)
            let history = history(stores)
            let shrunkFiles = try ["A.png", "B.png", "C.png"].map { try shrinkInPlace(in: stores, name: $0) }
            try FileManager.default.removeItem(at: shrunkFiles[0].file)
            stores.backups.delete(shrunkFiles[1].backup)
            let runs = shrunkFiles.map { HistoryStore.UserFileRun(backup: $0.backup, originalType: .png) }
            let pasteboard = FakePasteboard(png: Fixture.minimal)

            let result = await history.undo(runs, to: pasteboard) { false }

            #expect(result == .restoredFiles(inFile: 1, onClipboard: 1, lost: 1))
            #expect(result.putsNewFile)
            #expect(await pasteboard.files.count == 1)
        }
    }

    /// Undo of a drop (#169) where every file is lost: the result is the one-file result for
    /// that case, so the capsule says what a one-file Undo says.
    @Test(arguments: ["backups gone", "clipboard changed"])
    func undoOfSeveralFilesWithEveryFileLostGivesTheOneFileResult(_ loss: String) async throws {
        try await withTemporaryFolder { folder in
            let stores = Stores(folder)
            let history = history(stores)
            let shrunkFiles = try ["A.png", "B.png"].map { try shrinkInPlace(in: stores, name: $0) }
            let pasteboard = FakePasteboard(png: Fixture.minimal)
            for (file, backup) in shrunkFiles {
                if loss == "backups gone" { stores.backups.delete(backup) } else { try FileManager.default.removeItem(at: file) }
            }
            if loss == "clipboard changed" { await pasteboard.copyBeforeContentsWrite(Fixture.compressible) }
            let runs = shrunkFiles.map { HistoryStore.UserFileRun(backup: $0.backup, originalType: .png) }

            let result = await history.undo(runs, to: pasteboard) { false }

            #expect(result == (loss == "backups gone" ? .originalMissing : .clipboardChanged))
        }
    }

    @Test func aClipboardEntryStillRestoresItsImageToTheClipboard() async throws {
        try await withTemporaryFolder { folder in
            let stores = Stores(folder)
            let entry = try #require(await record(history(stores), backup: nil))
            let pasteboard = FakePasteboard(png: Fixture.minimal)

            #expect(await history(stores).copyOriginal(of: entry, to: pasteboard) == .restored)

            #expect(await pasteboard.contents == [[
                PasteboardEntry(type: "public.png", data: original),
                PasteboardEntry(type: ClipboardPolicy.markerType, data: Data()),
            ]])
        }
    }

    // MARK: - Backups go with their entries

    @Test func deletingAnEntryDeletesItsBackupAndBookmark() async throws {
        try await withTemporaryFolder { folder in
            let stores = Stores(folder)
            let history = history(stores)
            let kept = try #require(await record(history, backup: try shrinkInPlace(in: stores, name: "A.png").backup))
            let deleted = try #require(await record(history, backup: try shrinkInPlace(in: stores, name: "B.png").backup))

            await history.delete(deleted)

            #expect(stores.backupFolders == [kept.backup!.uuidString])
        }
    }

    @Test func clearHistoryDeletesEveryBackup() async throws {
        try await withTemporaryFolder { folder in
            let stores = Stores(folder)
            let history = history(stores)
            await record(history, backup: try shrinkInPlace(in: stores, name: "A.png").backup)
            await record(history, backup: try shrinkInPlace(in: stores, name: "B.png").backup)

            await history.clear()

            #expect(stores.backupFolders.isEmpty)
        }
    }

    @Test(arguments: [HistoryRetention.oneDay, .sevenDays, .thirtyDays])
    func anExpiredEntrysBackupIsDeletedWhileRunningAndAtLaunch(_ retention: HistoryRetention) async throws {
        try await withTemporaryFolder { folder in
            let stores = Stores(folder)
            let history = history(stores, retention: retention)
            await record(history, backup: try shrinkInPlace(in: stores, name: "A.png").backup)
            date.advance(by: retention.maximumAge! - 60)
            let recent = try #require(await record(history, backup: try shrinkInPlace(in: stores, name: "B.png").backup))
            date.advance(by: 120)

            _ = await history.pruneAndList()
            #expect(stores.backupFolders == [recent.backup!.uuidString])

            date.advance(by: retention.maximumAge!)
            _ = await self.history(Stores(folder), retention: retention).pruneAndList()
            #expect(stores.backupFolders.isEmpty)
        }
    }

    @Test func untilIClearItKeepsOldBackups() async throws {
        try await withTemporaryFolder { folder in
            let stores = Stores(folder)
            let entry = try #require(
                await record(history(stores, retention: .untilCleared), backup: try shrinkInPlace(in: stores).backup)
            )
            date.advance(by: 400 * 86_400)

            #expect(await history(stores, retention: .untilCleared).pruneAndList() == [entry])
            #expect(stores.backupFolders == [entry.backup!.uuidString])
        }
    }

    @Test(arguments: HistoryMaximumSize.allCases)
    func overMaximumStoredTheOldestEntrysBackupIsDeleted(_ maximum: HistoryMaximumSize) async throws {
        try await withTemporaryFolder { folder in
            let stores = Stores(folder)
            let history = history(stores, maximumSize: maximum.bytes)
            let oldest = try #require(await record(history, backup: try shrinkInPlace(in: stores, name: "A.png").backup))
            date.advance(by: 60)
            let newest = try #require(await record(history, backup: try shrinkInPlace(in: stores, name: "B.png").backup))
            #expect(stores.backupFolders == [oldest.backup!.uuidString, newest.backup!.uuidString])

            // Each entry keeps 2,200 bytes, its backup's 1,000 included: 3,000 keeps the newest.
            await history.apply(HistoryLimits(retention: .sevenDays, maximumSize: 3_000))

            #expect(stores.backupFolders == [newest.backup!.uuidString])
        }
    }

    /// The backup's original counts toward Maximum stored, so History and its backups together
    /// stay under it.
    @Test func aBackupCountsTowardMaximumStored() async throws {
        try await withTemporaryFolder { folder in
            let stores = Stores(folder)
            // Two entries keep 2,400 bytes of History data, and 2,000 more in their backups.
            let history = history(stores, maximumSize: 4_000)
            _ = try #require(await record(history, backup: try shrinkInPlace(in: stores, name: "A.png").backup))
            date.advance(by: 60)
            let newest = try #require(await record(history, backup: try shrinkInPlace(in: stores, name: "B.png").backup))

            #expect(await history.pruneAndList() == [newest])
            #expect(stores.backupFolders == [newest.backup!.uuidString])
        }
    }

    @Test func turningHistoryOffDeletesEveryBackup() async throws {
        try await withTemporaryFolder { folder in
            let stores = Stores(folder)
            let history = history(stores)
            await record(history, backup: try shrinkInPlace(in: stores).backup)

            await history.apply(HistoryLimits(retention: .off, maximumSize: 500_000_000))

            #expect(stores.backupFolders.isEmpty)
        }
    }

    /// With Keep history Off there is no entry, but the capsule's Undo still puts the original
    /// back: the backup lives until the next shrink, or until Scrunch quits.
    @Test func withHistoryOffABackupLivesUntilTheNextShrink() async throws {
        try await withTemporaryFolder { folder in
            let stores = Stores(folder)
            let history = history(stores, retention: .off)
            let (file, first) = try shrinkInPlace(in: stores, name: "A.png")
            #expect(await record(history, backup: first) == nil)
            _ = await history.pruneAndList()
            let pasteboard = FakePasteboard(png: Fixture.minimal)

            #expect(await history.restore(backup: first, originalType: .png, to: pasteboard) == .restoredInFile)
            #expect(try Data(contentsOf: file) == original)

            let second = try shrinkInPlace(in: stores, name: "B.png").backup
            await record(history, backup: second)
            #expect(stores.backupFolders == [second.uuidString])
        }
    }

    /// The same through `recordLater`, as a drop records its run.
    @Test func withHistoryOffABackupHandedOffWithoutWaitingLivesUntilTheNextShrink() async throws {
        try await withTemporaryFolder { folder in
            let stores = Stores(folder)
            let history = history(stores, retention: .off)
            func recordLater(_ backup: BackupStore.ID) -> HistoryEntry.ID? {
                history.recordLater(
                    original: original, originalType: .png, optimized: shrunk, optimizedType: .png, preset: .balanced, backup: backup
                )
            }
            let first = try shrinkInPlace(in: stores, name: "A.png").backup
            #expect(recordLater(first) == nil)
            await history.finishWrites()
            #expect(stores.backupFolders == [first.uuidString])

            let second = try shrinkInPlace(in: stores, name: "B.png").backup
            _ = recordLater(second)
            await history.finishWrites()

            #expect(stores.backupFolders == [second.uuidString])
        }
    }

    /// A clipboard shrink is a next shrink too: the backup kept for Undo goes.
    @Test func withHistoryOffAClipboardShrinkDeletesTheBackupKeptForUndo() async throws {
        try await withTemporaryFolder { folder in
            let stores = Stores(folder)
            let history = history(stores, retention: .off)
            let first = try shrinkInPlace(in: stores, name: "A.png").backup
            history.recordLater(
                original: original, originalType: .png, optimized: shrunk, optimizedType: .png, preset: .balanced, backup: first
            )
            await history.finishWrites()

            history.recordLater(original: original, originalType: .png, optimized: shrunk, optimizedType: .png, preset: .balanced)
            await history.finishWrites()

            #expect(stores.backupFolders.isEmpty)
        }
    }

    @Test func withHistoryOffEveryBackupIsDeletedAtQuitAndAtLaunch() async throws {
        try await withTemporaryFolder { folder in
            let stores = Stores(folder)
            let history = history(stores, retention: .off)
            await record(history, backup: try shrinkInPlace(in: stores, name: "A.png").backup)

            history.quit()
            #expect(stores.backupFolders.isEmpty)

            // A backup an earlier run left behind, say after a crash.
            let left = try shrinkInPlace(in: stores, name: "B.png").backup
            stores.backups.claim(left)
            _ = await self.history(Stores(folder), retention: .off).pruneAndList()
            #expect(stores.backupFolders.isEmpty)
        }
    }

    @Test func withHistoryOnQuitKeepsTheBackups() async throws {
        try await withTemporaryFolder { folder in
            let stores = Stores(folder)
            let history = history(stores)
            let entry = try #require(await record(history, backup: try shrinkInPlace(in: stores).backup))

            history.quit()

            #expect(stores.backupFolders == [entry.backup!.uuidString])
        }
    }

    /// A drop backs the file up before it writes and records the run after: a prune in between
    /// keeps the backup.
    @Test func aBackupNotYetRecordedSurvivesAPrune() async throws {
        try await withTemporaryFolder { folder in
            let stores = Stores(folder)
            let history = history(stores)
            let backup = try shrinkInPlace(in: stores).backup

            _ = await history.pruneAndList()
            await history.clear()

            #expect(stores.backupFolders == [backup.uuidString])
        }
    }

    @Test func aBackupNoEntryNamesIsDeletedAtLaunch() async throws {
        try await withTemporaryFolder { folder in
            let stores = Stores(folder)
            let entry = try #require(await record(history(stores), backup: try shrinkInPlace(in: stores, name: "A.png").backup))
            let stray = try shrinkInPlace(in: stores, name: "B.png").backup
            stores.backups.claim(stray)

            _ = await history(Stores(folder)).pruneAndList()

            #expect(stores.backupFolders == [entry.backup!.uuidString])
        }
    }
}
