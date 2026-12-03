import Foundation
import ScrunchCore
import Testing

/// A new empty folder for one test, deleted after it by its exact path.
func withTemporaryFolder(_ body: (URL) async throws -> Void) async rethrows {
    let folder = FileManager.default.temporaryDirectory.appending(path: "scrunch-test-\(UUID().uuidString)", directoryHint: .isDirectory)
    try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    try await body(folder)
}

func mode(of url: URL) -> Int? {
    var info = stat()
    guard lstat(url.path(percentEncoded: false), &info) == 0 else { return nil }
    return Int(info.st_mode & 0o777)
}

func folders(in url: URL) -> [String] {
    (try? FileManager.default.contentsOfDirectory(atPath: url.path(percentEncoded: false))) ?? []
}

@Suite struct ShrunkCopyStoreTests {
    @Test func savesACopyWithTheOriginalNameInAFolderOfItsOwn() async throws {
        try await withTemporaryFolder { folder in
            let store = ShrunkCopyStore(directory: folder.appending(path: "Copies"))

            let copy = try store.save(Data([1, 2, 3]), named: "Screen Shot.png")

            #expect(copy.lastPathComponent == "Screen Shot.png")
            #expect(copy.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.pathComponents
                == store.directory.standardizedFileURL.pathComponents)
            #expect(try Data(contentsOf: copy) == Data([1, 2, 3]))
            let other = try store.save(Data([4]), named: "Screen Shot.png")
            #expect(other != copy)
            #expect(store.hasCopies)
        }
    }

    @Test func theFoldersHaveMode0700() async throws {
        try await withTemporaryFolder { folder in
            let store = ShrunkCopyStore(directory: folder.appending(path: "Copies"))

            let copy = try store.save(Data([1]), named: "a.png")

            #expect(mode(of: store.directory) == 0o700)
            #expect(mode(of: copy.deletingLastPathComponent()) == 0o700)
        }
    }

    @Test func anExistingFolderIsSetTo0700() async throws {
        try await withTemporaryFolder { folder in
            let directory = folder.appending(path: "Copies")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])

            _ = try ShrunkCopyStore(directory: directory).save(Data([1]), named: "a.png")

            #expect(mode(of: directory) == 0o700)
        }
    }

    @Test(arguments: ["../../escaped.png", "..", ".", "", "a/../../b.png", "/etc/escaped.png", "x\0/../y.png"])
    func aNameCannotLeaveItsFolder(_ name: String) async throws {
        try await withTemporaryFolder { folder in
            let store = ShrunkCopyStore(directory: folder.appending(path: "Copies"))

            let copy = try store.save(Data([1]), named: name)

            let parent = copy.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL
            #expect(parent.pathComponents == store.directory.standardizedFileURL.pathComponents)
            #expect(folders(in: folder) == ["Copies"])
            #expect(try Data(contentsOf: copy) == Data([1]))
        }
    }

    @Test func aDirectoryThatIsASymbolicLinkIsNotWrittenThrough() async throws {
        try await withTemporaryFolder { folder in
            let target = folder.appending(path: "Elsewhere")
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            let link = folder.appending(path: "Copies")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            try Data([9]).write(to: target.appending(path: "keep"))
            let store = ShrunkCopyStore(directory: link)

            #expect(throws: ShrunkCopyStore.Failure.notADirectory) { try store.save(Data([1]), named: "a.png") }
            store.removeAll()
            store.prune(changeCount: 1)

            #expect(folders(in: target) == ["keep"])
            #expect(!store.hasCopies)
        }
    }

    @Test func theCopyOnTheClipboardIsKeptAndDeletedOnceTheClipboardMovesOn() async throws {
        try await withTemporaryFolder { folder in
            let store = ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            let first = try store.save(Data([1]), named: "a.png")
            store.commit([first], wroteAt: 5)

            store.prune(changeCount: 5)
            #expect(FileManager.default.fileExists(atPath: first.path(percentEncoded: false)))

            let second = try store.save(Data([2]), named: "a.png")
            store.commit([second], wroteAt: 6)
            #expect(!FileManager.default.fileExists(atPath: first.path(percentEncoded: false)))
            #expect(FileManager.default.fileExists(atPath: second.path(percentEncoded: false)))

            store.prune(changeCount: 7)
            #expect(!store.hasCopies)
            #expect(folders(in: store.directory) == [])
        }
    }

    /// Several copied files (#73): every copy stays while the clipboard refers to it, and all go
    /// once it refers to none.
    @Test func everyCopyOnTheClipboardIsKeptAndAllAreDeletedOnceTheClipboardMovesOn() async throws {
        try await withTemporaryFolder { folder in
            let store = ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            let copies = [try store.save(Data([1]), named: "a.png"), try store.save(Data([2]), named: "b.jpg")]
            store.commit(copies, wroteAt: 5)

            store.prune(changeCount: 5)
            store.prune(changeCount: 6, referencing: copies + [folder.appending(path: "report.pdf")])

            for copy in copies { #expect(FileManager.default.fileExists(atPath: copy.path(percentEncoded: false))) }
            store.prune(changeCount: 7, referencing: [folder.appending(path: "other.png")])
            #expect(!store.hasCopies)
        }
    }

    /// A later write of the same run replaces one copy and keeps the others.
    @Test func aCommitKeepsOnlyTheCopiesItNames() async throws {
        try await withTemporaryFolder { folder in
            let store = ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            let a = try store.save(Data([1]), named: "a.png")
            store.commit([a], wroteAt: 5)
            let b = try store.save(Data([2]), named: "b.png")
            store.commit([a, b], wroteAt: 6)
            let smallerB = try store.save(Data([3]), named: "b.png")
            store.commit([a, smallerB], wroteAt: 7)

            #expect(FileManager.default.fileExists(atPath: a.path(percentEncoded: false)))
            #expect(!FileManager.default.fileExists(atPath: b.path(percentEncoded: false)))
            #expect(FileManager.default.fileExists(atPath: smallerB.path(percentEncoded: false)))
        }
    }

    /// A change count read before the copy's write, as by a check that started before a run
    /// committed the copy, keeps the copy (#65 review).
    @Test func aChangeCountFromBeforeTheWriteKeepsTheCopy() async throws {
        try await withTemporaryFolder { folder in
            let store = ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            let copy = try store.save(Data([1]), named: "a.png")
            store.commit([copy], wroteAt: 6)

            store.prune(changeCount: 5)

            #expect(FileManager.default.fileExists(atPath: copy.path(percentEncoded: false)))
            store.prune(changeCount: 7)
            #expect(!store.hasCopies)
        }
    }

    @Test func aCopyTheClipboardStillRefersToIsKept() async throws {
        try await withTemporaryFolder { folder in
            let store = ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            let copy = try store.save(Data([1]), named: "a.png")
            store.commit([copy], wroteAt: 6)

            store.prune(changeCount: 7, referencing: [copy])
            store.prune(changeCount: 7)

            #expect(FileManager.default.fileExists(atPath: copy.path(percentEncoded: false)))
            store.prune(changeCount: 8, referencing: [folder.appending(path: "elsewhere/a.png")])
            #expect(!store.hasCopies)
        }
    }

    @Test func aCopyNotYetOnTheClipboardIsNotPruned() async throws {
        try await withTemporaryFolder { folder in
            let store = ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            let pending = try store.save(Data([1]), named: "a.png")

            store.prune(changeCount: 3)

            #expect(FileManager.default.fileExists(atPath: pending.path(percentEncoded: false)))
            store.discard(pending)
            #expect(!store.hasCopies)
        }
    }

    @Test func copiesFromAnEarlierRunAreDeletedAtLaunch() async throws {
        try await withTemporaryFolder { folder in
            let directory = folder.appending(path: "Copies")
            let earlier = ShrunkCopyStore(directory: directory)
            earlier.commit([try earlier.save(Data([1]), named: "a.png")], wroteAt: 1)
            _ = try earlier.save(Data([2]), named: "b.jpg")

            let launched = ShrunkCopyStore(directory: directory)
            launched.removeAll()

            #expect(!launched.hasCopies)
            #expect(folders(in: directory) == [])
        }
    }

    @Test func removingAllWithNoFolderDoesNothing() async {
        await withTemporaryFolder { folder in
            let store = ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            store.removeAll()
            #expect(!store.hasCopies)
            #expect(folders(in: folder) == [])
        }
    }
}
