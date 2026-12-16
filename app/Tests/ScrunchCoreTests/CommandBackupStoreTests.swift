import Foundation
import ScrunchCommandLine
import Testing

/// The scrunch command's own backups (#256): one folder per backup under the command's folder,
/// with the original bytes and a record of the file.
@Suite struct CommandBackupStoreTests {
    /// Paths in the folder as the store records them: with no link in the folder's path, as
    /// `/var` is on macOS.
    private func file(_ name: String, in folder: URL, _ data: Data = Data("original".utf8)) throws -> String {
        let file = real(folder).appending(path: name)
        try data.write(to: file)
        return file.path(percentEncoded: false)
    }

    @Test func aBackupKeepsTheOriginalBytesAndTheFilesPathInAFolderOfItsOwn() async throws {
        try await withTemporaryFolder { folder in
            let store = CommandBackupStore(directory: folder.appending(path: "CommandBackups"))
            let path = try file("a.png", in: folder)

            let id = try store.backUp(path)

            #expect(folders(in: store.directory) == [id.uuidString])
            #expect(mode(of: store.directory.appending(path: id.uuidString)) == 0o700)
            #expect(try Data(contentsOf: store.originalURL(of: id)) == Data("original".utf8))
            let record = try #require(store.record(of: id))
            #expect(record.path == path)
            #expect(record.name == "a.png")
            #expect(record.newName == nil)
        }
    }

    /// Once the command put the result in place, the record says how it left the file: under a
    /// new name after a format change, and its size, modification date and hash.
    @Test func theRecordSaysHowTheCommandLeftTheFile() async throws {
        try await withTemporaryFolder { folder in
            let store = CommandBackupStore(directory: folder.appending(path: "CommandBackups"))
            let path = try file("a.png", in: folder)
            let id = try store.backUp(path)
            let converted = try file("a.webp", in: folder, Data("tiny".utf8))
            try FileManager.default.removeItem(atPath: path)

            store.recordLeft(id, newName: "a.webp")

            let record = try #require(store.record(of: id))
            #expect(record.newName == "a.webp")
            #expect(record.currentPath == converted)
            #expect(store.isAsLeft(id))
            try Data("edit".utf8).write(to: URL(filePath: converted))
            #expect(!store.isAsLeft(id))
        }
    }

    @Test func aDeletedBackupIsGone() async throws {
        try await withTemporaryFolder { folder in
            let store = CommandBackupStore(directory: folder.appending(path: "CommandBackups"))
            let id = try store.backUp(try file("a.png", in: folder))

            store.delete(id)

            #expect(folders(in: store.directory).isEmpty)
            #expect(store.record(of: id) == nil)
        }
    }

    @Test func aFileThatCannotBeReadGetsNoBackup() async throws {
        try await withTemporaryFolder { folder in
            let store = CommandBackupStore(directory: folder.appending(path: "CommandBackups"))

            #expect(throws: (any Error).self) { try store.backUp(folder.appending(path: "missing.png").path(percentEncoded: false)) }
            #expect(folders(in: store.directory).isEmpty)
        }
    }

    /// The newest backup of a file, found by its own name or by the name it got after a format
    /// change.
    @Test func theNewestBackupOfAFileIsFoundByEitherName() async throws {
        try await withTemporaryFolder { folder in
            let store = CommandBackupStore(directory: folder.appending(path: "CommandBackups"))
            let path = try file("a.png", in: folder)
            let older = try store.backUp(path)
            let newer = try store.backUp(path)
            store.recordLeft(newer, newName: "a.webp")
            let other = try store.backUp(try file("b.png", in: folder))

            #expect(store.newest(for: path) == newer)
            #expect(store.newest(for: real(folder).appending(path: "a.webp").path(percentEncoded: false)) == newer)
            #expect(store.newest(for: real(folder).appending(path: "b.png").path(percentEncoded: false)) == other)
            #expect(store.newest(for: real(folder).appending(path: "c.png").path(percentEncoded: false)) == nil)
            #expect(older != newer)
        }
    }

    private func real(_ folder: URL) -> URL {
        URL(filePath: realpath(folder.path(percentEncoded: false), nil).map { defer { free($0) }; return String(cString: $0) } ?? "")
    }
}
