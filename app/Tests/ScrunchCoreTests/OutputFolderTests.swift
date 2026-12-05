import Foundation
import ScrunchCore
import Testing

/// Finding the output folder chosen in Settings (#109) from its bookmark.
@Suite struct OutputFolderTests {
    private func makeFolder(_ path: String, in folder: URL) throws -> URL {
        let url = folder.appending(path: path, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func aFolderIsFoundByItsBookmarkWithItsName() async throws {
        try await withTemporaryFolder { folder in
            let output = try makeFolder("Shrunk", in: folder)
            let bookmark = try SecurityScopedFileAccess().bookmark(for: output)

            let found = try #require(OutputFolder.find(bookmark))

            #expect(found.url.standardizedFileURL.path == output.standardizedFileURL.path)
            #expect(found.name == "Shrunk")
            #expect(found.refreshedBookmark == nil)
        }
    }

    /// The warning row form from docs/design, with its title from the design note.
    @Test func theNotFoundWarningSaysFilesAreSkipped() {
        #expect(OutputFolder.notFoundNotice.title == "Output folder not found")
        #expect(OutputFolder.notFoundNotice.detail.hasPrefix("Shrunk files are skipped."))
    }

    @Test func aDeletedFolderIsNotFound() async throws {
        try await withTemporaryFolder { folder in
            let output = try makeFolder("Shrunk", in: folder)
            let bookmark = try SecurityScopedFileAccess().bookmark(for: output)
            try FileManager.default.removeItem(at: output)

            #expect(OutputFolder.find(bookmark) == nil)
        }
    }

    /// The bookmark follows the folder to the Trash, but a folder there counts as not found.
    @Test func aFolderInTheTrashIsNotFound() async throws {
        try await withTemporaryFolder { folder in
            let output = try makeFolder("Shrunk", in: folder)
            let bookmark = try SecurityScopedFileAccess().bookmark(for: output)
            let trash = try makeFolder(".Trash", in: folder)
            try FileManager.default.moveItem(at: output, to: trash.appending(path: "Shrunk"))

            #expect(OutputFolder.find(bookmark) == nil)
        }
    }

    @Test(arguments: [
        ("/Users/someone/.Trash/Shrunk", true),
        ("/Volumes/Disk/.Trashes/501/Shrunk", true),
        ("/Users/someone/Pictures/Shrunk", false),
        ("/Users/someone/Pictures/Trash/Shrunk", false),
    ])
    func whatCountsAsInTheTrash(_ path: String, _ inTrash: Bool) {
        #expect(OutputFolder.isInTrash(URL(filePath: path, directoryHint: .isDirectory)) == inTrash)
    }

    /// Apple's guidance for a stale bookmark that still resolves: make it again, keep the new one.
    @Test func aStaleBookmarkFindsTheFolderAndGivesANewBookmark() async throws {
        try await withTemporaryFolder { folder in
            let output = try makeFolder("Shrunk", in: folder)
            let access = StaleBookmarkAccess()
            let bookmark = try SecurityScopedFileAccess().bookmark(for: output)

            let found = try #require(OutputFolder.find(bookmark, access: access))

            #expect(found.name == "Shrunk")
            #expect(found.refreshedBookmark == StaleBookmarkAccess.fresh)
        }
    }
}

/// Real bookmarks, but every one resolves as stale, and a new one is `fresh`.
struct StaleBookmarkAccess: BackupFileAccess {
    static let fresh = Data("fresh bookmark".utf8)
    private let real = SecurityScopedFileAccess()

    func bookmark(for file: URL) throws -> Data { Self.fresh }
    func resolve(_ bookmark: Data) -> URL? { nil }
    func resolveAllowingStale(_ bookmark: Data) -> (url: URL, isStale: Bool)? {
        real.resolveAllowingStale(bookmark).map { ($0.url, true) }
    }
    func withAccess<T>(to file: URL, _ body: () throws -> T) rethrows -> T { try body() }
}
