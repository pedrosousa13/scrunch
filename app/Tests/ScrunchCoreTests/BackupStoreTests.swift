import Foundation
@testable import ScrunchCore
import Synchronization
import Testing

/// The file's inode, to tell that a restore kept the same file.
func inode(of url: URL) -> UInt64? {
    var info = stat()
    guard stat(url.path(percentEncoded: false), &info) == 0 else { return nil }
    return UInt64(info.st_ino)
}

@Suite struct BackupStoreTests {
    private let original = Data(repeating: 7, count: 1_000)
    private let shrunk = Data(repeating: 3, count: 200)

    /// A user file with the original bytes in it, in `folder`.
    private func userFile(in folder: URL) throws -> URL {
        let file = folder.appending(path: "Photo.png")
        try original.write(to: file)
        return file
    }

    @Test func aRestorePutsTheOriginalBytesBackInTheSameFile() async throws {
        try await withTemporaryFolder { folder in
            let file = try userFile(in: folder)
            let before = inode(of: file)
            let store = BackupStore(directory: folder.appending(path: "Backups"))

            // What #103, #108 and #109 do: back the file up, then write over it in place.
            let backup = try store.backUp(file) { try FileHandle(forWritingTo: $0).truncateAndWrite(shrunk) }

            #expect(store.restore(backup) == .restored)

            #expect(try Data(contentsOf: file) == original)
            #expect(inode(of: file) == before)
        }
    }

    /// A restored original keeps its Finder tags, creation date, modification date and Date
    /// Added (#110).
    @Test func aRestoredOriginalKeepsItsTagsAndDates() async throws {
        try await withTemporaryFolder { folder in
            let file = try userFile(in: folder)
            try tagAndBackDate(file)
            let before = try FinderAttributes(of: file)
            let store = BackupStore(directory: folder.appending(path: "Backups"))
            let backup = try store.backUp(file) { try FileHandle(forWritingTo: $0).truncateAndWrite(shrunk) }

            #expect(store.restore(backup) == .restored)

            #expect(try FinderAttributes(of: file) == before)
        }
    }

    /// With "Keep file dates and tags" off, a restore gives the file the restore's time as its
    /// modification date, not the original's (#110).
    @Test func withKeepingDatesOffARestoreGetsTheRestoreTime() async throws {
        try await withTemporaryFolder { folder in
            let file = try userFile(in: folder)
            try tagAndBackDate(file)
            let store = BackupStore(directory: folder.appending(path: "Backups"))
            let backup = try store.backUp(file, keepFileAttributes: false) { try FileHandle(forWritingTo: $0).truncateAndWrite(shrunk) }
            let start = Date()

            #expect(store.restore(backup, keepFileAttributes: false) == .restored)

            let modified = try #require(try FinderAttributes(of: file).modified)
            #expect(modified >= start.addingTimeInterval(-1))
        }
    }

    @Test func aMovedFileIsNotWrittenAndItsOriginalComesBack() async throws {
        try await withTemporaryFolder { folder in
            let file = try userFile(in: folder)
            let store = BackupStore(directory: folder.appending(path: "Backups"))
            let backup = try store.backUp(file) { try FileHandle(forWritingTo: $0).truncateAndWrite(shrunk) }
            let moved = folder.appending(path: "Moved.png")
            try FileManager.default.moveItem(at: file, to: moved)

            #expect(Given(store.restore(backup)) == .fileGone(original))
            #expect(try Data(contentsOf: moved) == shrunk)
        }
    }

    @Test func aDeletedFileGivesItsOriginalBack() async throws {
        try await withTemporaryFolder { folder in
            let file = try userFile(in: folder)
            let store = BackupStore(directory: folder.appending(path: "Backups"))
            let backup = try store.backUp(file) { try FileHandle(forWritingTo: $0).truncateAndWrite(shrunk) }
            try FileManager.default.removeItem(at: file)

            #expect(Given(store.restore(backup)) == .fileGone(original))
            #expect(!FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
        }
    }

    /// A symbolic link backs up the file it points to, and the restore goes into that file.
    @Test func aSymbolicLinkBacksUpAndRestoresItsTarget() async throws {
        try await withTemporaryFolder { folder in
            let target = try userFile(in: folder)
            let link = folder.appending(path: "Link.png")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            let before = inode(of: target)
            let store = BackupStore(directory: folder.appending(path: "Backups"))

            let backup = try store.backUp(link) { try FileHandle(forWritingTo: $0).truncateAndWrite(shrunk) }

            #expect(store.restore(backup) == .restored)
            #expect(try Data(contentsOf: target) == original)
            #expect(inode(of: target) == before)
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path(percentEncoded: false))
                == target.path(percentEncoded: false))
        }
    }

    /// Through a symbolic link, the file it points to keeps its Finder Tags and dates (#110), as
    /// `save` backs up that file.
    @Test func aSymbolicLinksTargetKeepsItsTagsAndDates() async throws {
        try await withTemporaryFolder { folder in
            let target = try userFile(in: folder)
            try tagAndBackDate(target)
            let link = folder.appending(path: "Link.png")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            let before = try FinderAttributes(of: target)
            let store = BackupStore(directory: folder.appending(path: "Backups"))

            let backup = try store.backUp(link) { try FileHandle(forWritingTo: $0).truncateAndWrite(shrunk) }
            #expect(try FinderAttributes(of: target) == before)

            #expect(store.restore(backup) == .restored)
            #expect(try FinderAttributes(of: target) == before)
        }
    }

    /// An edit that keeps the file's size and modification date, as an app that keeps dates can
    /// make, is still a change (#110): the restore does not write over it.
    @Test func anEditThatKeepsTheSizeAndDateIsStillAChange() async throws {
        try await withTemporaryFolder { folder in
            let file = try userFile(in: folder)
            let store = BackupStore(directory: folder.appending(path: "Backups"))
            let backup = try store.backUp(file) { try FileHandle(forWritingTo: $0).truncateAndWrite(shrunk) }
            var left = stat()
            #expect(stat(file.path(percentEncoded: false), &left) == 0)
            let edited = Data(repeating: 9, count: shrunk.count)
            try FileHandle(forWritingTo: file).truncateAndWrite(edited)
            var times = [left.st_atimespec, left.st_mtimespec]
            #expect(utimensat(AT_FDCWD, file.path(percentEncoded: false), &times, 0) == 0)
            var now = stat()
            #expect(stat(file.path(percentEncoded: false), &now) == 0)
            #expect(now.st_size == left.st_size)
            #expect(now.st_mtimespec.tv_sec == left.st_mtimespec.tv_sec && now.st_mtimespec.tv_nsec == left.st_mtimespec.tv_nsec)

            #expect(Given(store.restore(backup)) == .fileChanged(original))
            #expect(try Data(contentsOf: file) == edited)
        }
    }

    /// A backup made before #110 recorded only the size and modification date: an unchanged file
    /// still restores.
    @Test func aBackupWithTheOldFingerprintStillRestores() async throws {
        try await withTemporaryFolder { folder in
            let file = try userFile(in: folder)
            let backups = folder.appending(path: "Backups")
            let store = BackupStore(directory: backups)
            let backup = try store.backUp(file) { try FileHandle(forWritingTo: $0).truncateAndWrite(shrunk) }
            var info = stat()
            #expect(stat(file.path(percentEncoded: false), &info) == 0)
            let old = "\(info.st_size) \(info.st_mtimespec.tv_sec) \(info.st_mtimespec.tv_nsec)"
            try Data(old.utf8).write(to: backups.appending(path: backup.uuidString).appending(path: "fingerprint"))

            #expect(store.restore(backup) == .restored)
            #expect(try Data(contentsOf: file) == original)
        }
    }

    /// A write that fails part way is not a file that is gone: the restore says so, and the
    /// original comes back for a new file.
    @Test func aWriteThatFailsPartWayIsReportedAsAWriteFailure() async throws {
        try await withTemporaryFolder { folder in
            let file = try userFile(in: folder)
            let store = BackupStore(directory: folder.appending(path: "Backups"), access: FailingWriteAccess())
            let backup = try store.backUp(file) { try FileHandle(forWritingTo: $0).truncateAndWrite(shrunk) }

            #expect(Given(store.restore(backup)) == .writeFailed(original))
        }
    }

    /// The user changed the file after Scrunch wrote it: the restore does not write over the
    /// change, and the original comes back for a new file.
    @Test func aFileChangedSinceScrunchWroteItIsNotWritten() async throws {
        try await withTemporaryFolder { folder in
            let file = try userFile(in: folder)
            let store = BackupStore(directory: folder.appending(path: "Backups"))
            let backup = try store.backUp(file) { try FileHandle(forWritingTo: $0).truncateAndWrite(shrunk) }
            let edited = Data(repeating: 9, count: 300)
            try FileHandle(forWritingTo: file).truncateAndWrite(edited)

            #expect(Given(store.restore(backup)) == .fileChanged(original))
            #expect(try Data(contentsOf: file) == edited)
        }
    }

    /// Producers must write in place: a file replaced by a new one (an atomic write) is a
    /// different file, so the restore does not write into it.
    @Test func aFileReplacedByAnAtomicWriteIsNotWritten() async throws {
        try await withTemporaryFolder { folder in
            let file = try userFile(in: folder)
            let store = BackupStore(directory: folder.appending(path: "Backups"))
            let backup = try store.backUp(file) { try shrunk.write(to: $0, options: .atomic) }

            #expect(Given(store.restore(backup)) == .fileGone(original))
            #expect(try Data(contentsOf: file) == shrunk)
        }
    }

    /// The write starts only once the original is on disk in the backup.
    @Test func theWriteRunsOnlyOnceTheBackupIsOnDisk() async throws {
        try await withTemporaryFolder { folder in
            let file = try userFile(in: folder)
            let store = BackupStore(directory: folder.appending(path: "Backups"))
            var backedUp: Data?

            try store.backUp(file) { written in
                #expect(written == file)
                let backup = try #require(folders(in: store.directory).first)
                backedUp = try Data(contentsOf: store.directory.appending(path: "\(backup)/original"))
                try FileHandle(forWritingTo: written).truncateAndWrite(shrunk)
            }

            #expect(backedUp == original)
        }
    }

    /// A write that fails part way: the original goes back in the file, the same file, the backup
    /// goes, and the error reaches the producer.
    @Test func aFailedWritePutsTheOriginalBackAndLeavesNoBackup() async throws {
        struct WriteFailed: Error {}
        try await withTemporaryFolder { folder in
            let file = try userFile(in: folder)
            let before = inode(of: file)
            let store = BackupStore(directory: folder.appending(path: "Backups"))

            #expect(throws: WriteFailed.self) {
                try store.backUp(file) {
                    try FileHandle(forWritingTo: $0).truncateAndWrite(shrunk.prefix(50))
                    throw WriteFailed()
                }
            }

            #expect(try Data(contentsOf: file) == original)
            #expect(inode(of: file) == before)
            #expect(folders(in: store.directory).isEmpty)
        }
    }

    /// The write fails and so does putting the original back: the backup stays, so the original
    /// is not lost, and the producer gets the write's error.
    @Test func aFailedWriteThatCannotBeUndoneKeepsTheBackup() async throws {
        struct WriteFailed: Error {}
        try await withTemporaryFolder { folder in
            let file = try userFile(in: folder)
            let store = BackupStore(directory: folder.appending(path: "Backups"), access: FailingWriteAccess())

            #expect(throws: WriteFailed.self) {
                try store.backUp(file) {
                    try FileHandle(forWritingTo: $0).truncateAndWrite(shrunk)
                    throw WriteFailed()
                }
            }

            let backup = try #require(folders(in: store.directory).first)
            #expect(try Data(contentsOf: store.directory.appending(path: "\(backup)/original")) == original)
        }
    }

    @Test func eachBackupIsInAFolderOfItsOwnWithMode0700() async throws {
        try await withTemporaryFolder { folder in
            let store = BackupStore(directory: folder.appending(path: "Backups"))

            let backup = try store.backUp(try userFile(in: folder)) { _ in }

            #expect(folders(in: store.directory) == [backup.uuidString])
            #expect(mode(of: store.directory) == 0o700)
            #expect(mode(of: store.directory.appending(path: backup.uuidString)) == 0o700)
        }
    }

    @Test func aFileThatCannotBeReadIsNotBackedUp() async throws {
        await withTemporaryFolder { folder in
            let store = BackupStore(directory: folder.appending(path: "Backups"))

            var wrote = false
            #expect(throws: BackupStore.Failure.couldNotReadFile) {
                try store.backUp(folder.appending(path: "Missing.png")) { _ in wrote = true }
            }
            #expect(!wrote)
            #expect(folders(in: store.directory).isEmpty)
        }
    }

    @Test func deleteRemovesTheBackupAndItsBookmark() async throws {
        try await withTemporaryFolder { folder in
            let file = try userFile(in: folder)
            let store = BackupStore(directory: folder.appending(path: "Backups"))
            let kept = try store.backUp(file) { _ in }
            let deleted = try store.backUp(file) { _ in }

            store.delete(deleted)

            #expect(folders(in: store.directory) == [kept.uuidString])
            #expect(store.restore(deleted) == .backupMissing)
        }
    }

    /// A backup saved while `deleteAll` runs, after it starts and before it lists the folder,
    /// stays (#192): a prune never deletes the original of a file about to be written over.
    @Test func aBackupSavedWhileDeleteAllRunsStays() async throws {
        try await withTemporaryFolder { folder in
            let file = try userFile(in: folder)
            let store = Mutex<BackupStore?>(nil)
            let saved = Mutex<BackupStore.ID?>(nil)
            let backups = BackupStore(directory: folder.appending(path: "Backups")) { directory in
                // The first listing: a drop saves the next file's backup just before it.
                if saved.withLock({ $0 }) == nil, let store = store.withLock({ $0 }) {
                    let id = try? store.backUp(file) { _ in }
                    saved.withLock { $0 = id }
                }
                return BackupStore.names(in: directory)
            }
            store.withLock { $0 = backups }

            backups.deleteAll()

            let id = try #require(saved.withLock { $0 })
            #expect(folders(in: backups.directory) == [id.uuidString])
            #expect(backups.restore(id) == .restored)
        }
    }

    @Test func deleteAllKeepsOnlyTheNamedAndThePendingBackups() async throws {
        try await withTemporaryFolder { folder in
            let file = try userFile(in: folder)
            let store = BackupStore(directory: folder.appending(path: "Backups"))
            let named = try store.backUp(file) { _ in }
            let claimed = try store.backUp(file) { _ in }
            let pending = try store.backUp(file) { _ in }
            store.claim(named)
            store.claim(claimed)

            store.deleteAll(keeping: [named])

            #expect(Set(folders(in: store.directory)) == [named.uuidString, pending.uuidString])
            store.claim(pending)
            store.deleteAll()
            #expect(folders(in: store.directory).isEmpty)
        }
    }

    // MARK: New files in the output folder (#109)

    /// A shrunk copy in `folder/Out`, recorded with the folder's bookmark.
    private func recordedCopy(in folder: URL, store: BackupStore) throws -> (output: URL, copy: URL, id: BackupStore.ID) {
        let output = folder.appending(path: "Out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        let copy = output.appending(path: "Photo.png")
        try shrunk.write(to: copy)
        let id = try store.recordCopy(copy, in: SecurityScopedFileAccess().bookmark(for: output))
        return (output, copy, id)
    }

    /// The sandbox lets Scrunch remove a file only with access to its folder: the delete runs
    /// inside the output folder's access, and the copy's own access inside that.
    @Test func aCopyIsDeletedWithAccessToItsFolder() async throws {
        try await withTemporaryFolder { folder in
            let access = AccessRecorder()
            let store = BackupStore(directory: folder.appending(path: "Backups"), access: access)
            let (output, copy, id) = try recordedCopy(in: folder, store: store)
            access.clear()

            #expect(store.restore(id) == .restored)

            #expect(!FileManager.default.fileExists(atPath: copy.path(percentEncoded: false)))
            // By name: the deleted copy's path no longer resolves /private/var to /var.
            #expect(access.accessed.map(\.lastPathComponent) == [output.lastPathComponent, copy.lastPathComponent])
        }
    }

    @Test func aCopyEditedSinceIsKept() async throws {
        try await withTemporaryFolder { folder in
            let store = BackupStore(directory: folder.appending(path: "Backups"))
            let (_, copy, id) = try recordedCopy(in: folder, store: store)
            try Data("edited".utf8).write(to: copy)

            #expect(store.restore(id) == .copyKept)
            #expect(try Data(contentsOf: copy) == Data("edited".utf8))
        }
    }

    @Test func aCopyThatCannotBeDeletedIsReported() async throws {
        try await withTemporaryFolder { folder in
            let store = BackupStore(directory: folder.appending(path: "Backups"))
            let (output, copy, id) = try recordedCopy(in: folder, store: store)
            let path = output.path(percentEncoded: false)
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path) }

            #expect(store.restore(id) == .copyNotDeleted)
            #expect(try Data(contentsOf: copy) == shrunk)
        }
    }

    /// A copy its bookmark no longer finds, as when the user renamed or moved it, is the user's
    /// now: Restore keeps it, as an edited one.
    @Test func aCopyTheUserMovedIsKept() async throws {
        try await withTemporaryFolder { folder in
            let store = BackupStore(directory: folder.appending(path: "Backups"))
            let (output, copy, id) = try recordedCopy(in: folder, store: store)
            let moved = output.appending(path: "Renamed.png")
            try FileManager.default.moveItem(at: copy, to: moved)

            #expect(store.restore(id) == .copyKept)
            #expect(try Data(contentsOf: moved) == shrunk)
        }
    }
}

/// Real bookmarks; records each file or folder access is asked for, in order.
final class AccessRecorder: BackupFileAccess, Sendable {
    private let real = SecurityScopedFileAccess()
    private let log = Mutex<[URL]>([])

    var accessed: [URL] { log.withLock { $0 } }
    func clear() { log.withLock { $0.removeAll() } }

    func bookmark(for file: URL) throws -> Data { try real.bookmark(for: file) }
    func resolve(_ bookmark: Data) -> URL? { real.resolve(bookmark) }
    func resolveAllowingStale(_ bookmark: Data) -> (url: URL, isStale: Bool)? { real.resolveAllowingStale(bookmark) }
    func withAccess<T>(to file: URL, _ body: () throws -> T) rethrows -> T {
        log.withLock { $0.append(file) }
        return try body()
    }
}

/// The budgets of ADR-0002's #105 amendment. A Swift timing test lives in a suite whose name ends
/// in `TimingTests`: scripts/test.sh skips those suites in the main run and runs them only in its
/// Timing step.
@Suite struct BackupStoreTimingTests {
    @Test func aBackupOfA10MBFileTakesUnder30msAndARestoreUnder50ms() async throws {
        try await withTemporaryFolder { folder in
            let file = folder.appending(path: "Photo.png")
            try Data((0..<10_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }).write(to: file)
            let store = BackupStore(directory: folder.appending(path: "Backups"))
            let clock = ContinuousClock()

            // A large output that does not repeat, so the hash of the file as Scrunch left it
            // (#110) is inside both times: the save hashes it, and the restore hashes it again.
            let output = Data((0..<10_000_000).map { UInt8(truncatingIfNeeded: ($0 &* 2_654_435_761) >> 13) })

            // The producer's write of the output is not the backup's cost: it is taken out.
            var backup: BackupStore.ID?
            var writing = Duration.zero
            let saving = try clock.measure {
                backup = try store.backUp(file) { written in
                    writing = try clock.measure { try FileHandle(forWritingTo: written).truncateAndWrite(output) }
                }
            } - writing
            var result: BackupStore.RestoreResult?
            let restoring = clock.measure { result = store.restore(backup!) }

            #expect(result == .restored)
            #expect(saving < .milliseconds(30))
            #expect(restoring < .milliseconds(50))
        }
    }
}

/// Real bookmarks, but every write into the file stops part way, as when the disk fills.
struct FailingWriteAccess: BackupFileAccess {
    struct DiskFull: Error {}
    private let real = SecurityScopedFileAccess()

    func bookmark(for file: URL) throws -> Data { try real.bookmark(for: file) }
    func resolve(_ bookmark: Data) -> URL? { real.resolve(bookmark) }
    func withAccess<T>(to file: URL, _ body: () throws -> T) rethrows -> T { try body() }

    func write(_ data: Data, into file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: data.prefix(data.count / 2))
        throw DiskFull()
    }

    func write(contentsOf source: URL, into file: URL) throws {
        try write(Data(contentsOf: source), into: file)
    }
}

/// A restore's case, with the bytes of the original that a file gone, changed or not written
/// gives (the backup's copy of it), to compare with the original.
private enum Given: Equatable {
    case fileGone(Data?)
    case fileChanged(Data?)
    case writeFailed(Data?)
    case other(BackupStore.RestoreResult)

    init(_ result: BackupStore.RestoreResult) {
        switch result {
        case let .fileGone(file): self = .fileGone(try? Data(contentsOf: file))
        case let .fileChanged(file): self = .fileChanged(try? Data(contentsOf: file))
        case let .writeFailed(file): self = .writeFailed(try? Data(contentsOf: file))
        default: self = .other(result)
        }
    }
}

private extension FileHandle {
    func truncateAndWrite(_ data: Data) throws {
        try truncate(atOffset: 0)
        try write(contentsOf: data)
        try close()
    }
}
