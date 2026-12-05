import Foundation
import ScrunchCore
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

    @Test func aMovedFileIsNotWrittenAndItsOriginalComesBack() async throws {
        try await withTemporaryFolder { folder in
            let file = try userFile(in: folder)
            let store = BackupStore(directory: folder.appending(path: "Backups"))
            let backup = try store.backUp(file) { try FileHandle(forWritingTo: $0).truncateAndWrite(shrunk) }
            let moved = folder.appending(path: "Moved.png")
            try FileManager.default.moveItem(at: file, to: moved)

            #expect(store.restore(backup) == .fileGone(original: original))
            #expect(try Data(contentsOf: moved) == shrunk)
        }
    }

    @Test func aDeletedFileGivesItsOriginalBack() async throws {
        try await withTemporaryFolder { folder in
            let file = try userFile(in: folder)
            let store = BackupStore(directory: folder.appending(path: "Backups"))
            let backup = try store.backUp(file) { try FileHandle(forWritingTo: $0).truncateAndWrite(shrunk) }
            try FileManager.default.removeItem(at: file)

            #expect(store.restore(backup) == .fileGone(original: original))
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

    /// A write that fails part way is not a file that is gone: the restore says so, and the
    /// original comes back for a new file.
    @Test func aWriteThatFailsPartWayIsReportedAsAWriteFailure() async throws {
        try await withTemporaryFolder { folder in
            let file = try userFile(in: folder)
            let store = BackupStore(directory: folder.appending(path: "Backups"), access: FailingWriteAccess())
            let backup = try store.backUp(file) { try FileHandle(forWritingTo: $0).truncateAndWrite(shrunk) }

            #expect(store.restore(backup) == .writeFailed(original: original))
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

            #expect(store.restore(backup) == .fileChanged(original: original))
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

            #expect(store.restore(backup) == .fileGone(original: original))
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

            var backup: BackupStore.ID?
            // The write of one byte costs next to nothing next to the backup.
            let saving = try clock.measure {
                backup = try store.backUp(file) { try FileHandle(forWritingTo: $0).truncateAndWrite(Data([1])) }
            }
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
}

private extension FileHandle {
    func truncateAndWrite(_ data: Data) throws {
        try truncate(atOffset: 0)
        try write(contentsOf: data)
        try close()
    }
}
