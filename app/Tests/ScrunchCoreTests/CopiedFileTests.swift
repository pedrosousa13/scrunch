import Foundation
import ScrunchCore
import Testing

/// A copied image file is shrunk into a new copy, which goes on the clipboard (#65).
@Suite struct CopiedFileTests {
    func optimizer(_ pasteboard: some Pasteboard, copies: ShrunkCopyStore?, original: OriginalKeeper? = nil) -> ClipboardOptimizer {
        ClipboardOptimizer(
            pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), original: original, metadata: MetadataPolicy(),
            copies: copies
        )
    }

    func automatic(_ optimizer: ClipboardOptimizer) async -> ClipboardOutcome {
        await optimizer.runAutomatic(sourceApp: "com.apple.finder", rules: ClipboardRules(), quality: .balanced)
    }

    func write(_ data: Data, named name: String, in folder: URL) throws -> URL {
        let url = folder.appending(path: name)
        try data.write(to: url)
        return url
    }

    @Test(arguments: [("Screen Shot.png", Fixture.compressible, ImageType.png), ("photo.jpg", Fixture.photoJPEG, .jpeg)])
    func aCopiedImageFileIsShrunkIntoACopyAndTheOriginalIsLeftAsItIs(
        _ name: String, _ bytes: Data, _ type: ImageType
    ) async throws {
        try await withTemporaryFolder { folder in
            let file = try write(bytes, named: name, in: folder)
            let pasteboard = FakePasteboard(files: [file])
            let copies = ShrunkCopyStore(directory: folder.appending(path: "Copies"))

            let outcome = await automatic(optimizer(pasteboard, copies: copies))

            let copy = try #require(await pasteboard.writtenFile)
            let written = try Data(contentsOf: copy)
            #expect(outcome == .replaced(before: bytes.count, after: written.count))
            #expect(written.count < bytes.count)
            #expect(copy.lastPathComponent == name)
            #expect(copy.path(percentEncoded: false).hasPrefix(copies.directory.path(percentEncoded: false)))
            #expect(await pasteboard.image == written)
            #expect(await pasteboard.imageType == type)
            #expect(await pasteboard.types == [[FakePasteboard.fileURLType, type.rawValue, ClipboardPolicy.markerType]])
            #expect(try Data(contentsOf: file) == bytes)
        }
    }

    @Test func theHotkeyShrinksACopiedFileToo() async throws {
        try await withTemporaryFolder { folder in
            let file = try write(Fixture.compressible, named: "a.png", in: folder)
            let pasteboard = FakePasteboard(files: [file])

            let outcome = await optimizer(pasteboard, copies: ShrunkCopyStore(directory: folder.appending(path: "Copies")))
                .run(quality: .balanced)

            guard case .replaced = outcome else {
                Issue.record("expected a shrunk copy, got \(outcome)")
                return
            }
            #expect(await pasteboard.writtenFile != nil)
        }
    }

    @Test func anAlreadyOptimalFileLeavesTheClipboardAsItIs() async throws {
        try await withTemporaryFolder { folder in
            let file = try write(Fixture.minimal, named: "tiny.png", in: folder)
            let pasteboard = FakePasteboard(files: [file])
            let copies = ShrunkCopyStore(directory: folder.appending(path: "Copies"))

            let outcome = await automatic(optimizer(pasteboard, copies: copies))

            #expect(outcome == .unchanged(size: Fixture.minimal.count, reason: .alreadyOptimal))
            #expect(await pasteboard.writeCount == 0)
            #expect(await pasteboard.files == [file])
            #expect(!copies.hasCopies)
        }
    }

    @Test func withTheSettingOffACopiedFileIsSkippedAsBefore() async throws {
        try await withTemporaryFolder { folder in
            let file = try write(Fixture.compressible, named: "a.png", in: folder)
            let pasteboard = FakePasteboard(files: [file])

            #expect(await automatic(optimizer(pasteboard, copies: nil)) == .skipped(.fileURL))
            #expect(await pasteboard.writeCount == 0)
        }
    }

    @Test func severalFilesAreSkipped() async throws {
        try await withTemporaryFolder { folder in
            let files = [
                try write(Fixture.compressible, named: "a.png", in: folder),
                try write(Fixture.compressible, named: "b.png", in: folder),
            ]
            let pasteboard = FakePasteboard(files: files)
            let copies = ShrunkCopyStore(directory: folder.appending(path: "Copies"))

            #expect(await automatic(optimizer(pasteboard, copies: copies)) == .skipped(.multipleFiles))
            #expect(await optimizer(pasteboard, copies: copies).run(quality: .balanced) == .skipped(.multipleFiles))
            #expect(await pasteboard.writeCount == 0)
        }
    }

    @Test func aFolderIsSkipped() async throws {
        try await withTemporaryFolder { folder in
            let copied = folder.appending(path: "Pictures", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: copied, withIntermediateDirectories: false)
            let pasteboard = FakePasteboard(files: [copied])

            let outcome = await automatic(optimizer(pasteboard, copies: ShrunkCopyStore(directory: folder.appending(path: "Copies"))))

            #expect(outcome == .skipped(.folder))
        }
    }

    @Test(arguments: [
        ("notes.txt", Data("hello".utf8), SkipReason.notImageFile),
        ("photo.heic", Data([0, 0, 0, 0x18, 0x66, 0x74, 0x79, 0x70]), .unsupportedImage),
        // A PNG name on bytes that are neither PNG nor JPEG.
        ("fake.png", Data("not a png".utf8), .unsupportedImage),
    ])
    func aFileThatIsNotAPNGOrJPEGIsSkipped(_ name: String, _ bytes: Data, _ reason: SkipReason) async throws {
        try await withTemporaryFolder { folder in
            let file = try write(bytes, named: name, in: folder)
            let pasteboard = FakePasteboard(files: [file])

            let outcome = await automatic(optimizer(pasteboard, copies: ShrunkCopyStore(directory: folder.appending(path: "Copies"))))

            #expect(outcome == .skipped(reason))
            #expect(await pasteboard.writeCount == 0)
        }
    }

    @Test func aJPEGWithAPNGNameKeepsItsFormat() async throws {
        try await withTemporaryFolder { folder in
            let file = try write(Fixture.photoJPEG, named: "wrong.png", in: folder)
            let pasteboard = FakePasteboard(files: [file])

            _ = await automatic(optimizer(pasteboard, copies: ShrunkCopyStore(directory: folder.appending(path: "Copies"))))

            #expect(await pasteboard.imageType == .jpeg)
            #expect(await pasteboard.writtenFile?.lastPathComponent == "wrong.png")
        }
    }

    @Test func aMissingFileIsNotAvailable() async {
        await withTemporaryFolder { folder in
            let pasteboard = FakePasteboard(files: [folder.appending(path: "gone.png")])

            let outcome = await automatic(optimizer(pasteboard, copies: ShrunkCopyStore(directory: folder.appending(path: "Copies"))))

            #expect(outcome == .skipped(.fileNotAvailable))
        }
    }

    @Test func aSymbolicLinkIsNotFollowed() async throws {
        try await withTemporaryFolder { folder in
            let target = try write(Fixture.compressible, named: "target.png", in: folder)
            let link = folder.appending(path: "link.png")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            let pasteboard = FakePasteboard(files: [link])

            let outcome = await automatic(optimizer(pasteboard, copies: ShrunkCopyStore(directory: folder.appending(path: "Copies"))))

            #expect(outcome == .skipped(.fileNotAvailable))
            #expect(await pasteboard.writeCount == 0)
        }
    }

    @Test func aFileScrunchWroteIsNotShrunkAgain() async throws {
        try await withTemporaryFolder { folder in
            let file = try write(Fixture.compressible, named: "a.png", in: folder)
            let pasteboard = FakePasteboard(files: [file])
            let copies = ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            _ = await automatic(optimizer(pasteboard, copies: copies))
            let writes = await pasteboard.writeCount

            #expect(await automatic(optimizer(pasteboard, copies: copies)) == .skipped(.optimizedByScrunch))
            #expect(await optimizer(pasteboard, copies: copies).run(quality: .balanced) == .skipped(.optimizedByScrunch))
            #expect(await pasteboard.writeCount == writes)
        }
    }

    @Test func undoPutsTheOriginalFileBack() async throws {
        try await withTemporaryFolder { folder in
            let file = try write(Fixture.compressible, named: "a.png", in: folder)
            let pasteboard = FakePasteboard(files: [file])
            let original = OriginalKeeper(pasteboard: pasteboard)
            _ = await automatic(optimizer(pasteboard, copies: ShrunkCopyStore(directory: folder.appending(path: "Copies")), original: original))

            #expect(await original.restore())

            #expect(await pasteboard.files == [file])
            #expect(await pasteboard.types.first?.contains("public.png") == false)
        }
    }

    @Test func undoPutsTheFileURLBackWhenTheClipboardCouldNotBeReadAsItWas() async throws {
        try await withTemporaryFolder { folder in
            let file = try write(Fixture.compressible, named: "a.png", in: folder)
            let pasteboard = FakePasteboard(files: [file])
            await pasteboard.makeATypeUnreadable()
            let original = OriginalKeeper(pasteboard: pasteboard)
            _ = await automatic(optimizer(pasteboard, copies: ShrunkCopyStore(directory: folder.appending(path: "Copies")), original: original))

            #expect(await original.restore())

            #expect(await pasteboard.files == [file])
        }
    }

    @Test func theCopyIsDeletedOnceTheClipboardMovesOn() async throws {
        try await withTemporaryFolder { folder in
            let file = try write(Fixture.compressible, named: "a.png", in: folder)
            let pasteboard = FakePasteboard(files: [file])
            let copies = ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            _ = await automatic(optimizer(pasteboard, copies: copies))

            copies.prune(changeCount: await pasteboard.changeCount)
            #expect(copies.hasCopies)

            await pasteboard.copy(Fixture.minimal)
            copies.prune(changeCount: await pasteboard.changeCount)
            #expect(!copies.hasCopies)
            #expect(try Data(contentsOf: file) == Fixture.compressible)
        }
    }

    /// A clipboard manager that puts Scrunch's item back moves the change count, but the
    /// clipboard still refers to the copy (#65 review).
    @Test func theCopyIsKeptWhileTheClipboardStillRefersToIt() async throws {
        try await withTemporaryFolder { folder in
            let file = try write(Fixture.compressible, named: "a.png", in: folder)
            let pasteboard = FakePasteboard(files: [file])
            let copies = ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            _ = await automatic(optimizer(pasteboard, copies: copies))
            let item = try #require(await pasteboard.readContents()).items.map { $0.filter { $0.type != ClipboardPolicy.markerType } }
            let reads = await pasteboard.fileURLReads

            _ = await pasteboard.writeContents(item, ifChangeCountIs: await pasteboard.changeCount)

            #expect(await copies.prune(on: pasteboard))
            #expect(await pasteboard.fileURLReads == reads + 1)
            #expect(try Data(contentsOf: #require(await pasteboard.writtenFile)) == (await pasteboard.image))
        }
    }

    @Test func aClipboardScrunchDidNotWriteIsNeverReadToPrune() async throws {
        try await withTemporaryFolder { folder in
            let file = try write(Fixture.compressible, named: "a.png", in: folder)
            let pasteboard = FakePasteboard(files: [file])
            let copies = ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            _ = await automatic(optimizer(pasteboard, copies: copies))
            let reads = await pasteboard.fileURLReads
            // Finder copies another file: a file URL, but no marker.
            await pasteboard.copyFile(folder.appending(path: "other.png"))

            #expect(await copies.prune(on: pasteboard) == false)
            #expect(await pasteboard.fileURLReads == reads)
        }
    }

    @Test func withoutLeaveToReadAMovedOnClipboardDeletesTheCopyUnread() async throws {
        try await withTemporaryFolder { folder in
            let file = try write(Fixture.compressible, named: "a.png", in: folder)
            let pasteboard = FakePasteboard(files: [file])
            let copies = ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            _ = await automatic(optimizer(pasteboard, copies: copies))
            let item = try #require(await pasteboard.readContents()).items
            let reads = await pasteboard.fileURLReads
            // The same item again (a clipboard manager, say), with automatic mode paused or no
            // paste access: the clipboard is not read, so the copy goes.
            _ = await pasteboard.writeContents(item, ifChangeCountIs: await pasteboard.changeCount)

            #expect(await copies.prune(on: pasteboard, mayRead: false) == false)
            #expect(await pasteboard.fileURLReads == reads)
        }
    }

    @Test func undoDeletesTheCopy() async throws {
        try await withTemporaryFolder { folder in
            let file = try write(Fixture.compressible, named: "a.png", in: folder)
            let pasteboard = FakePasteboard(files: [file])
            let original = OriginalKeeper(pasteboard: pasteboard)
            let copies = ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            _ = await automatic(optimizer(pasteboard, copies: copies, original: original))

            #expect(await original.restore())

            // The restored item has the marker and the original's file URL, not the copy's.
            #expect(await copies.prune(on: pasteboard) == false)
            #expect(await pasteboard.files == [file])
        }
    }

    @Test func aCopyThatIsNotWrittenIsDeleted() async throws {
        try await withTemporaryFolder { folder in
            let file = try write(Fixture.compressible, named: "a.png", in: folder)
            let pasteboard = FakePasteboard(files: [file])
            await pasteboard.onWrite { _ in await pasteboard.copy(Fixture.minimal) }
            let copies = ShrunkCopyStore(directory: folder.appending(path: "Copies"))

            let outcome = await automatic(optimizer(pasteboard, copies: copies))

            #expect(outcome == .clipboardChanged)
            #expect(!copies.hasCopies)
        }
    }
}
