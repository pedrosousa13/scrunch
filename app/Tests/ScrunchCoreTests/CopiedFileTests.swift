import Foundation
import ScrunchCore
import ScrunchServiceProtocol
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

    /// The shrunk copy of a copied file carries Scrunch's mark (#115); the copied file does not.
    @Test func theShrunkCopyOfACopiedFileIsMarked() async throws {
        try await withTemporaryFolder { folder in
            let file = try write(Fixture.compressible, named: "a.png", in: folder)
            let pasteboard = FakePasteboard(files: [file])
            let copies = ShrunkCopyStore(directory: folder.appending(path: "Copies"))

            _ = await automatic(optimizer(pasteboard, copies: copies))

            let copy = try #require(await pasteboard.writtenFile)
            #expect(ShrunkMark.isMarked(copy))
            #expect(!ShrunkMark.isMarked(file))
        }
    }

    /// A copied file Scrunch already shrank, as a drop does (#115), is skipped while "Skip files
    /// Scrunch already shrank" is on, and shrunk into a copy when it is off.
    @Test(arguments: [true, false])
    func aCopiedFileScrunchAlreadyShrankIsSkippedOnlyWithTheSettingOn(_ skipShrunkFiles: Bool) async throws {
        try await withTemporaryFolder { folder in
            let file = try write(Fixture.compressible, named: "a.png", in: folder)
            ShrunkMark.mark(file)
            let pasteboard = FakePasteboard(files: [file])
            let optimizer = ClipboardOptimizer(
                pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy(),
                copies: ShrunkCopyStore(directory: folder.appending(path: "Copies")), shrinkHDR: true, pureRustPNG: false,
                ownPNGQuantizer: false, pureRustJPEG: false, skipShrunkFiles: skipShrunkFiles
            )

            let outcome = await automatic(optimizer)

            if skipShrunkFiles {
                #expect(outcome == .skipped(.alreadyShrunk))
                #expect(await pasteboard.writeCount == 0)
            } else {
                guard case .replaced = outcome else {
                    Issue.record("expected a shrunk copy, got \(outcome)")
                    return
                }
            }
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

    /// Several copied files (#73): each PNG or JPEG becomes a shrunk copy, every other file stays
    /// in its place, and the originals do not change.
    @Test func severalImageFilesAreEachShrunkAndOtherFilesStayInTheirPlace() async throws {
        try await withTemporaryFolder { folder in
            let files = [
                try write(Fixture.compressible, named: "a.png", in: folder),
                try write(Data("%PDF-1.4".utf8), named: "report.pdf", in: folder),
                try write(Fixture.photoJPEG, named: "b.jpg", in: folder),
            ]
            let pasteboard = FakePasteboard(files: files)
            let pdfItem = try #require(await pasteboard.contents?[1])
            let copies = ShrunkCopyStore(directory: folder.appending(path: "Copies"))

            let outcome = await automatic(optimizer(pasteboard, copies: copies))

            let onClipboard = await pasteboard.files
            #expect(onClipboard.count == 3)
            #expect(onClipboard[0].lastPathComponent == "a.png" && onClipboard[0] != files[0])
            #expect(onClipboard[1] == files[1])
            #expect(onClipboard[2].lastPathComponent == "b.jpg" && onClipboard[2] != files[2])
            let shrunkA = try Data(contentsOf: onClipboard[0])
            let shrunkB = try Data(contentsOf: onClipboard[2])
            #expect(outcome == .filesReplaced(
                shrunk: 2, files: 3, before: Fixture.compressible.count + Fixture.photoJPEG.count, after: shrunkA.count + shrunkB.count
            ))
            let items = try #require(await pasteboard.contents)
            #expect(items[0] == [
                PasteboardEntry(type: FakePasteboard.fileURLType, data: Data(onClipboard[0].absoluteString.utf8)),
                PasteboardEntry(type: ImageType.png.rawValue, data: shrunkA),
                PasteboardEntry(type: ClipboardPolicy.markerType, data: Data()),
            ])
            #expect(items[1] == pdfItem)
            #expect(items[2].contains(PasteboardEntry(type: ImageType.jpeg.rawValue, data: shrunkB)))
            #expect(try Data(contentsOf: files[0]) == Fixture.compressible)
            #expect(try Data(contentsOf: files[2]) == Fixture.photoJPEG)
            copies.prune(changeCount: await pasteboard.changeCount)
            #expect(FileManager.default.fileExists(atPath: onClipboard[0].path(percentEncoded: false)))
            #expect(FileManager.default.fileExists(atPath: onClipboard[2].path(percentEncoded: false)))
        }
    }

    /// In a run over several files, a file that does not get smaller is not shrunk (#73 review):
    /// an HDR image whose metadata the engine blanks keeps its original item, gets no copy, and
    /// counts nowhere.
    @Test(arguments: [false, true])
    func anHDRFileAmongSeveralKeepsItsOriginalItem(lost: Bool) async throws {
        try await withTemporaryFolder { folder in
            let files = [
                try write(Fixture.compressible, named: "a.png", in: folder),
                try write(Fixture.photoJPEG, named: "hdr.jpg", in: folder),
            ]
            let pasteboard = FakePasteboard(files: files)
            let hdrItem = try #require(await pasteboard.contents?[1])
            let blanked = Data(repeating: 7, count: Fixture.photoJPEG.count)
            let engine = HDRFileEngine(hdr: Fixture.photoJPEG, answer: lost ? .hdrFlattened(blanked) : .hdrMetadataRemoved(blanked))
            let directory = FileManager.default.temporaryDirectory.appending(path: "scrunch-history-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let history = HistoryStore(directory: directory, limits: HistoryLimits(retention: .sevenDays, maximumSize: 500_000_000))
            let optimizer = ClipboardOptimizer(
                pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy(), history: history,
                copies: ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            )

            let outcome = await automatic(optimizer)
            await history.finishWrites()

            let onClipboard = await pasteboard.files
            let shrunkA = try Data(contentsOf: onClipboard[0])
            #expect(outcome == .filesReplaced(shrunk: 1, files: 2, before: Fixture.compressible.count, after: shrunkA.count))
            #expect(onClipboard[1] == files[1])
            #expect(try #require(await pasteboard.contents)[1] == hdrItem)
            #expect(await pasteboard.writtenFiles.allSatisfy { $0.lastPathComponent == "a.png" })
            #expect(await history.pruneAndList().map(\.originalSize) == [Fixture.compressible.count])
        }
    }

    /// An HDR image that gets smaller and stays HDR (#171) is shrunk as any other file among
    /// several: a copy on the clipboard, in the total, and its own History entry, HDR kept.
    @Test func anHDRFileThatGetsSmallerAmongSeveralIsShrunk() async throws {
        try await withTemporaryFolder { folder in
            let files = [
                try write(Fixture.compressible, named: "a.png", in: folder),
                try write(Fixture.photoJPEG, named: "hdr.jpg", in: folder),
            ]
            let pasteboard = FakePasteboard(files: files)
            let blanked = Data(repeating: 7, count: Fixture.photoJPEG.count)
            let shrunk = Fixture.photoJPEG.prefix(Fixture.photoJPEG.count / 2)
            let engine = HDRFileEngine(hdr: Fixture.photoJPEG, answer: .hdrShrunk(shrunk), fast: .hdrMetadataRemoved(blanked))
            let directory = FileManager.default.temporaryDirectory.appending(path: "scrunch-history-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let history = HistoryStore(directory: directory, limits: HistoryLimits(retention: .sevenDays, maximumSize: 500_000_000))
            let optimizer = ClipboardOptimizer(
                pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy(), history: history,
                copies: ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            )

            let outcome = await automatic(optimizer)
            await history.finishWrites()

            let onClipboard = await pasteboard.files
            let shrunkA = try Data(contentsOf: onClipboard[0])
            #expect(try Data(contentsOf: onClipboard[1]) == shrunk)
            #expect(outcome == .filesReplaced(
                shrunk: 2, files: 2, before: Fixture.compressible.count + Fixture.photoJPEG.count, after: shrunkA.count + shrunk.count
            ))
            let entries = await history.pruneAndList()
            #expect(Set(entries.map(\.originalSize)) == [Fixture.compressible.count, Fixture.photoJPEG.count])
            #expect(entries.first { $0.originalSize == Fixture.photoJPEG.count }?.hdr == .kept)
            #expect(entries.first { $0.originalSize == Fixture.photoJPEG.count }?.optimizedSize == shrunk.count)
        }
    }

    /// With "Shrink HDR images" off (#171), an HDR file that would get smaller keeps its item,
    /// as every HDR file did before #171.
    @Test func withShrinkHDRImagesOffAnHDRFileThatWouldGetSmallerIsLeftAsItIs() async throws {
        try await withTemporaryFolder { folder in
            let files = [
                try write(Fixture.photoJPEG, named: "a.jpg", in: folder),
                try write(Fixture.photoJPEG, named: "b.jpg", in: folder),
            ]
            let pasteboard = FakePasteboard(files: files)
            let blanked = Data(repeating: 7, count: Fixture.photoJPEG.count)
            let shrunk = Fixture.photoJPEG.prefix(Fixture.photoJPEG.count / 2)
            let engine = HDRFileEngine(hdr: Fixture.photoJPEG, answer: .hdrShrunk(shrunk), fast: .hdrMetadataRemoved(blanked))
            let copies = ShrunkCopyStore(directory: folder.appending(path: "Copies"))

            let outcome = await automatic(ClipboardOptimizer(
                pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy(), copies: copies,
                shrinkHDR: false
            ))

            #expect(outcome == .unchanged(size: 2 * Fixture.photoJPEG.count, reason: .hdr))
            #expect(await pasteboard.writeCount == 0)
            #expect(!copies.hasCopies)
        }
    }

    @Test func whenEveryFileIsHDRTheClipboardIsLeftAsItIs() async throws {
        try await withTemporaryFolder { folder in
            let files = [
                try write(Fixture.photoJPEG, named: "a.jpg", in: folder),
                try write(Fixture.photoJPEG, named: "b.jpg", in: folder),
            ]
            let pasteboard = FakePasteboard(files: files)
            let engine = HDRFileEngine(hdr: Fixture.photoJPEG, answer: .hdrMetadataRemoved(Data(repeating: 7, count: Fixture.photoJPEG.count)))
            let copies = ShrunkCopyStore(directory: folder.appending(path: "Copies"))

            let outcome = await automatic(ClipboardOptimizer(
                pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy(), copies: copies
            ))

            #expect(outcome == .unchanged(size: 2 * Fixture.photoJPEG.count, reason: .hdr))
            #expect(await pasteboard.writeCount == 0)
            #expect(!copies.hasCopies)
        }
    }

    /// HDR shows only when every image is HDR; any other mix that gets no smaller is Already
    /// optimal (#73 review).
    @Test func anHDRFileAndAnAlreadyOptimalFileAreAlreadyOptimal() async throws {
        try await withTemporaryFolder { folder in
            let files = [
                try write(Fixture.photoJPEG, named: "hdr.jpg", in: folder),
                try write(Fixture.minimal, named: "tiny.png", in: folder),
            ]
            let pasteboard = FakePasteboard(files: files)
            let engine = HDRFileEngine(hdr: Fixture.photoJPEG, answer: .hdrFlattened(Data(repeating: 7, count: Fixture.photoJPEG.count)))
            let copies = ShrunkCopyStore(directory: folder.appending(path: "Copies"))

            let outcome = await automatic(ClipboardOptimizer(
                pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy(), copies: copies
            ))

            #expect(outcome == .unchanged(size: Fixture.photoJPEG.count + Fixture.minimal.count, reason: .alreadyOptimal))
            #expect(await pasteboard.writeCount == 0)
            #expect(!copies.hasCopies)
        }
    }

    /// A result the same size as the file, or larger, is not written over several files.
    @Test func aResultNoSmallerThanTheFileKeepsItsOriginalItem() async throws {
        try await withTemporaryFolder { folder in
            let files = [
                try write(Fixture.compressible, named: "a.png", in: folder),
                try write(Fixture.compressible, named: "b.png", in: folder),
            ]
            let pasteboard = FakePasteboard(files: files)
            let items = try #require(await pasteboard.contents)
            let engine = TwoTierEngine(
                fast: .changed(pngBytes(Fixture.compressible.count), transparent: false),
                final: .changed(pngBytes(Fixture.compressible.count + 10), transparent: false)
            )
            let directory = FileManager.default.temporaryDirectory.appending(path: "scrunch-history-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let history = HistoryStore(directory: directory, limits: HistoryLimits(retention: .sevenDays, maximumSize: 500_000_000))
            let copies = ShrunkCopyStore(directory: folder.appending(path: "Copies"))

            let outcome = await automatic(ClipboardOptimizer(
                pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy(), history: history,
                copies: copies
            ))
            await history.finishWrites()

            #expect(outcome == .unchanged(size: 2 * Fixture.compressible.count, reason: .alreadyOptimal))
            #expect(await pasteboard.writeCount == 0)
            #expect(await pasteboard.contents == items)
            #expect(!copies.hasCopies)
            #expect(await history.pruneAndList().isEmpty)
        }
    }

    @Test func theHotkeyShrinksSeveralCopiedFilesToo() async throws {
        try await withTemporaryFolder { folder in
            let files = [
                try write(Fixture.compressible, named: "a.png", in: folder),
                try write(Fixture.compressible, named: "b.png", in: folder),
            ]
            let pasteboard = FakePasteboard(files: files)

            let outcome = await optimizer(pasteboard, copies: ShrunkCopyStore(directory: folder.appending(path: "Copies")))
                .run(quality: .balanced)

            guard case .filesReplaced(shrunk: 2, files: 2, _, _) = outcome else {
                Issue.record("expected two shrunk copies, got \(outcome)")
                return
            }
            #expect(await pasteboard.files.allSatisfy { !files.contains($0) })
        }
    }

    @Test func whenNoFileGetsSmallerTheClipboardIsLeftAsItIs() async throws {
        try await withTemporaryFolder { folder in
            let files = [
                try write(Fixture.minimal, named: "a.png", in: folder),
                try write(Data("%PDF-1.4".utf8), named: "report.pdf", in: folder),
                try write(Fixture.minimal, named: "b.png", in: folder),
            ]
            let pasteboard = FakePasteboard(files: files)
            let copies = ShrunkCopyStore(directory: folder.appending(path: "Copies"))

            let outcome = await automatic(optimizer(pasteboard, copies: copies))

            #expect(outcome == .unchanged(size: 2 * Fixture.minimal.count, reason: .alreadyOptimal))
            #expect(await pasteboard.writeCount == 0)
            #expect(await pasteboard.files == files)
            #expect(!copies.hasCopies)
        }
    }

    @Test func severalFilesWithNoImageAreSkipped() async throws {
        try await withTemporaryFolder { folder in
            let pictures = folder.appending(path: "Pictures", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: false)
            let pdf = try write(Data("%PDF-1.4".utf8), named: "report.pdf", in: folder)
            let notes = try write(Data("hello".utf8), named: "notes.txt", in: folder)
            let copies = ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            let mixed = FakePasteboard(files: [pdf, pictures])
            let documents = FakePasteboard(files: [pdf, notes])

            #expect(await automatic(optimizer(mixed, copies: copies)) == .skipped(.noImageFiles))
            #expect(await optimizer(mixed, copies: copies).run(quality: .balanced) == .skipped(.noImageFiles))
            #expect(await automatic(optimizer(documents, copies: copies)) == .skipped(.notImageFile))
            #expect(await mixed.writeCount == 0)
            #expect(await documents.writeCount == 0)
        }
    }

    @Test func undoPutsEveryOriginalFileBack() async throws {
        try await withTemporaryFolder { folder in
            let files = [
                try write(Fixture.compressible, named: "a.png", in: folder),
                try write(Data("%PDF-1.4".utf8), named: "report.pdf", in: folder),
                try write(Fixture.compressible, named: "b.png", in: folder),
            ]
            let pasteboard = FakePasteboard(files: files)
            let original = OriginalKeeper(pasteboard: pasteboard)
            let copies = ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            _ = await automatic(optimizer(pasteboard, copies: copies, original: original))

            #expect(await original.restore())

            #expect(await pasteboard.files == files)
            #expect(await copies.prune(on: pasteboard) == false)
        }
    }

    /// Fit under (#121) and the minus button (#116) shrink an image on the clipboard again, not a
    /// copied file's copy: the capsule offers neither.
    @Test func aShrunkCopiedFileOffersNoFitUnder() async throws {
        try await withTemporaryFolder { folder in
            let file = try write(Fixture.compressible, named: "a.png", in: folder)
            let pasteboard = FakePasteboard(files: [file])
            let original = OriginalKeeper(pasteboard: pasteboard)
            let copies = ShrunkCopyStore(directory: folder.appending(path: "Copies"))

            let outcome = await automatic(optimizer(pasteboard, copies: copies, original: original))

            let settings = ResultDownscaler.Settings(
                metadata: MetadataPolicy(), pureRustPNG: false, ownPNGQuantizer: false, pureRustJPEG: false, keepFileAttributes: true
            )
            guard case .replaced = outcome else {
                Issue.record("not shrunk: \(outcome)")
                return
            }
            #expect(ResultDownscaler(
                for: outcome, userFileRuns: [], fileSource: nil, clipboard: original,
                backups: BackupStore(directory: folder.appending(path: "Backups")), engine: LocalEngine(), settings: settings
            ) == nil)
        }
    }

    @Test func undoPutsEveryFileURLBackWhenTheClipboardCouldNotBeReadAsItWas() async throws {
        try await withTemporaryFolder { folder in
            let files = [
                try write(Fixture.compressible, named: "a.png", in: folder),
                try write(Fixture.compressible, named: "b.png", in: folder),
            ]
            let pasteboard = FakePasteboard(files: files)
            await pasteboard.makeATypeUnreadable()
            let original = OriginalKeeper(pasteboard: pasteboard)
            _ = await automatic(optimizer(pasteboard, copies: ShrunkCopyStore(directory: folder.appending(path: "Copies")), original: original))

            #expect(await original.restore())

            #expect(await pasteboard.files == files)
        }
    }

    /// Each file gets its own full search, with no time limit (#172), however long the files
    /// before it took.
    @Test func eachFileGetsItsOwnFullSearch() async throws {
        try await withTemporaryFolder { folder in
            let files = [
                try write(Fixture.compressible, named: "a.png", in: folder),
                try write(Fixture.compressible, named: "b.png", in: folder),
            ]
            let clock = TestClock()
            let engine = TwoTierEngine(
                fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false),
                duringFast: { clock.advance(by: .seconds(2)) }
            )
            let optimizer = ClipboardOptimizer(
                pasteboard: FakePasteboard(files: files), engine: engine, clock: clock, metadata: MetadataPolicy(),
                copies: ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            )

            let outcome = await automatic(optimizer)

            #expect(await engine.finalBudgets == [nil, nil])
            #expect(outcome == .filesReplaced(shrunk: 2, files: 2, before: 2 * Fixture.compressible.count, after: 60))
        }
    }

    /// A new copy during the run stops it: the next file is not shrunk, and the copy stays.
    @Test func aNewCopyDuringTheRunStopsIt() async throws {
        try await withTemporaryFolder { folder in
            let files = [
                try write(Fixture.compressible, named: "a.png", in: folder),
                try write(Fixture.compressible, named: "b.png", in: folder),
            ]
            let pasteboard = FakePasteboard(files: files)
            let engine = TwoTierEngine(
                fast: .unchanged(.alreadyOptimal), final: .changed(pngBytes(30), transparent: false),
                beforeFinal: { await pasteboard.copy(Fixture.minimal) }
            )
            let copies = ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            let optimizer = ClipboardOptimizer(
                pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy(), copies: copies
            )

            let outcome = await automatic(optimizer)

            #expect(outcome == .clipboardChanged)
            #expect(await engine.finalInputs.count == 1)
            #expect(await pasteboard.png == Fixture.minimal)
            #expect(await pasteboard.writeCount == 0)
            #expect(!copies.hasCopies)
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

    /// A copied HEIC file (#161) is shrunk by the decoder helper, as the app's engine does it,
    /// into a HEIC copy. Its format comes from its bytes, whatever its name says: a `.heif` name
    /// (`public.heif`) is read as a `.heic` one is.
    @Test(arguments: ["photo.heic", "photo.heif", "mislabeled.jpg", "mislabeled.png"])
    func aCopiedHEICFileIsShrunkIntoAHEICCopy(_ name: String) async throws {
        try await withTemporaryFolder { folder in
            let file = try write(Fixture.photoHEIC, named: name, in: folder)
            let pasteboard = FakePasteboard(files: [file])
            let helper = InProcessHelper()
            let optimizer = ClipboardOptimizer(
                pasteboard: pasteboard, engine: helper.engine(), clock: TestClock(), metadata: MetadataPolicy(),
                copies: ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            )

            let outcome = await automatic(optimizer)

            let copy = try #require(await pasteboard.writtenFile)
            let written = try Data(contentsOf: copy)
            #expect(outcome == .replaced(before: Fixture.photoHEIC.count, after: written.count))
            #expect(written.count < Fixture.photoHEIC.count)
            #expect(await pasteboard.imageType == .heic)
            #expect(copy.lastPathComponent == name)
            #expect(try Data(contentsOf: file) == Fixture.photoHEIC)
        }
    }

    /// A copied WebP file (#162) is shrunk by the decoder helper into a WebP copy. Its format
    /// comes from its bytes (the RIFF signature), whatever its name says.
    @Test(arguments: ["photo.webp", "mislabeled.png", "mislabeled.jpg"])
    func aCopiedWebPFileIsShrunkIntoAWebPCopy(_ name: String) async throws {
        try await withTemporaryFolder { folder in
            let file = try write(Fixture.photoWebP, named: name, in: folder)
            let pasteboard = FakePasteboard(files: [file])
            let helper = InProcessHelper()
            let optimizer = ClipboardOptimizer(
                pasteboard: pasteboard, engine: helper.engine(), clock: TestClock(), metadata: MetadataPolicy(),
                copies: ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            )

            let outcome = await automatic(optimizer)

            let copy = try #require(await pasteboard.writtenFile)
            let written = try Data(contentsOf: copy)
            #expect(outcome == .replaced(before: Fixture.photoWebP.count, after: written.count))
            #expect(written.count < Fixture.photoWebP.count)
            #expect(await pasteboard.imageType == .webp)
            #expect(written.prefix(4) == Data("RIFF".utf8) && written.dropFirst(8).prefix(4) == Data("WEBP".utf8))
            #expect(try Data(contentsOf: file) == Fixture.photoWebP)
        }
    }

    /// A copied AVIF file (#163) is shrunk by the decoder helper into an AVIF copy. Its format
    /// comes from its bytes (the file type box's brands), whatever its name says.
    @Test(arguments: ["photo.avif", "mislabeled.heic", "mislabeled.png"])
    func aCopiedAVIFFileIsShrunkIntoAnAVIFCopy(_ name: String) async throws {
        try await withTemporaryFolder { folder in
            let file = try write(Fixture.photoAVIF, named: name, in: folder)
            let pasteboard = FakePasteboard(files: [file])
            let helper = InProcessHelper()
            let optimizer = ClipboardOptimizer(
                pasteboard: pasteboard, engine: helper.engine(), clock: TestClock(), metadata: MetadataPolicy(),
                copies: ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            )

            let outcome = await automatic(optimizer)

            let copy = try #require(await pasteboard.writtenFile)
            let written = try Data(contentsOf: copy)
            #expect(outcome == .replaced(before: Fixture.photoAVIF.count, after: written.count))
            #expect(written.count < Fixture.photoAVIF.count)
            #expect(await pasteboard.imageType == .avif)
            #expect(ImageType(signatureOf: written) == .avif)
            #expect(try Data(contentsOf: file) == Fixture.photoAVIF)
        }
    }

    /// A copied GIF file (#131) is shrunk by the decoder helper into a GIF copy with every frame.
    /// Its format comes from its bytes (its signature), whatever its name says.
    @Test(arguments: ["animated.gif", "animated.GIF", "mislabeled.png"])
    func aCopiedGIFFileIsShrunkIntoAGIFCopy(_ name: String) async throws {
        try await withTemporaryFolder { folder in
            let file = try write(Fixture.animatedGIF, named: name, in: folder)
            let pasteboard = FakePasteboard(files: [file])
            let helper = InProcessHelper()
            let optimizer = ClipboardOptimizer(
                pasteboard: pasteboard, engine: helper.engine(), clock: TestClock(), metadata: MetadataPolicy(),
                copies: ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            )

            let outcome = await automatic(optimizer)

            let copy = try #require(await pasteboard.writtenFile)
            let written = try Data(contentsOf: copy)
            #expect(outcome == .replaced(before: Fixture.animatedGIF.count, after: written.count))
            #expect(written.count < Fixture.animatedGIF.count)
            #expect(await pasteboard.imageType == .gif)
            #expect(ImageType(signatureOf: written) == .gif)
            #expect(try Data(contentsOf: file) == Fixture.animatedGIF)
        }
    }

    /// A copied WAV file (#139) is shrunk by the decoder helper into an MP3 copy under the MP3
    /// extension, and a copied FLAC into an AAC copy (M4A); the copied file stays as it is.
    @Test(arguments: [("Song.wav", Fixture.songWAV, "Song.mp3", ImageType.mp3), ("Song.flac", Fixture.songFLAC, "Song.m4a", .m4a)])
    func aCopiedSoundIsShrunkIntoAnMP3OrAACCopy(_ name: String, _ data: Data, _ copyName: String, _ type: ImageType) async throws {
        try await withTemporaryFolder { folder in
            let file = try write(data, named: name, in: folder)
            let pasteboard = FakePasteboard(files: [file])
            let optimizer = ClipboardOptimizer(
                pasteboard: pasteboard, engine: InProcessHelper().engine(), clock: TestClock(), metadata: MetadataPolicy(),
                copies: ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            )

            let outcome = await automatic(optimizer)

            let copy = try #require(await pasteboard.writtenFile)
            #expect(copy.lastPathComponent == copyName)
            let written = try Data(contentsOf: copy)
            #expect(written.count < data.count)
            #expect(outcome == .replaced(
                before: data.count, after: written.count, formats: FormatChange(from: ImageType(signatureOf: data)!, to: type)
            ))
            #expect(await pasteboard.imageType == type)
            #expect(try Data(contentsOf: file) == data)
        }
    }

    /// A copied TIFF file (#164) is shrunk by the decoder helper into a TIFF copy. Its format
    /// comes from its bytes (its header), whatever its name says.
    @Test(arguments: ["photo.tiff", "photo.TIF", "mislabeled.png", "mislabeled.jpg"])
    func aCopiedTIFFFileIsShrunkIntoATIFFCopy(_ name: String) async throws {
        try await withTemporaryFolder { folder in
            let file = try write(Fixture.photoTIFF, named: name, in: folder)
            let pasteboard = FakePasteboard(files: [file])
            let helper = InProcessHelper()
            let optimizer = ClipboardOptimizer(
                pasteboard: pasteboard, engine: helper.engine(), clock: TestClock(), metadata: MetadataPolicy(),
                copies: ShrunkCopyStore(directory: folder.appending(path: "Copies"))
            )

            let outcome = await automatic(optimizer)

            let copy = try #require(await pasteboard.writtenFile)
            let written = try Data(contentsOf: copy)
            #expect(outcome == .replaced(before: Fixture.photoTIFF.count, after: written.count))
            #expect(written.count < Fixture.photoTIFF.count)
            #expect(await pasteboard.imageType == .tiff)
            #expect(ImageType(signatureOf: written) == .tiff)
            #expect(try Data(contentsOf: file) == Fixture.photoTIFF)
        }
    }

    /// WebP is a RIFF file whose form type is "WEBP", and a WAV sound (#139) one whose form type is
    /// "WAVE"; another RIFF file (an AVI video) is not a file Scrunch reads.
    @Test(arguments: [("WEBP", ImageType?.some(.webp)), ("WAVE", .wav), ("AVI ", nil), ("webp", nil), ("wave", nil)])
    func aRIFFFileIsWebPByItsFormType(_ form: String, _ expected: ImageType?) {
        let header = Data("RIFF".utf8) + Data([100, 0, 0, 0]) + Data(form.utf8) + Data("VP8L".utf8)

        #expect(ImageType(signatureOf: header + Data(count: 100)) == expected)
    }

    /// An AIFF sound (#139) is an IFF file whose form type is "AIFF", or "AIFC" for a compressed
    /// or little-endian AIFF; a FLAC sound starts with "fLaC". Another IFF form is not a sound.
    @Test(arguments: [
        ("FORM\0\0\0\u{64}AIFFCOMM", ImageType?.some(.aiff)),
        ("FORM\0\0\0\u{64}AIFCFVER", .aiff),
        ("FORM\0\0\0\u{64}ILBMBMHD", nil),
        ("fLaC\0\0\0\u{22}", .flac),
        ("flac\0\0\0\u{22}", nil),
    ])
    func anAIFFOrFLACSoundIsToldByItsSignature(_ header: String, _ expected: ImageType?) {
        #expect(ImageType(signatureOf: Data(header.utf8) + Data(count: 100)) == expected)
    }

    /// A file type box's brands decide whether a HEIF file is a HEIC, whatever its name or type
    /// (`public.heic` or `public.heif`): an HEVC brand as the major brand, or the general HEIF
    /// brand with an HEVC brand among the compatible ones. HEIF with AV1 (AVIF, #163) or JPEG
    /// images is not HEIC.
    @Test(arguments: [
        ("heic", ["mif1", "heic"], ImageType?.some(.heic)),
        ("heix", ["mif1", "heix"], .heic),
        ("mif1", ["mif1", "heic"], .heic),
        ("mif1", ["miaf", "MiHE", "heix"], .heic),
        ("msf1", ["msf1", "hevc"], .heic),
        ("hevc", ["msf1", "hevc"], .heic),
        ("mif1", ["mif1"], nil),
        ("mif1", ["mif1", "avif"], .avif),
        ("avif", ["mif1", "avif"], .avif),
        ("mif1", ["mif1", "jpeg"], nil),
    ])
    func aHEIFFileIsHEICByItsBrands(_ major: String, _ compatible: [String], _ expected: ImageType?) {
        let size = 16 + 4 * compatible.count
        var box = Data([0, 0, 0, UInt8(size)]) + Data("ftyp\(major)".utf8) + Data([0, 0, 0, 0])
        for brand in compatible { box += Data(brand.utf8) }

        #expect(ImageType(signatureOf: box + Data(count: 100)) == expected)
    }

    /// A file type box's brands decide whether a file is an AVIF (#163), whatever its name or
    /// type: the AV1 image brand ("avif") or image sequence brand ("avis") as the major brand, or
    /// the general HEIF brand with one of them among the compatible ones.
    @Test(arguments: [
        ("avif", ["mif1", "avif"], ImageType?.some(.avif)),
        ("avis", ["avif", "avis", "msf1"], .avif),
        ("mif1", ["miaf", "avif"], .avif),
        ("msf1", ["msf1", "avis"], .avif),
        ("mif1", ["mif1", "miaf"], nil),
        ("AVIF", ["mif1"], nil),
        ("isom", ["isom", "avif"], nil),
    ])
    func aHEIFFileIsAVIFByItsBrands(_ major: String, _ compatible: [String], _ expected: ImageType?) {
        let size = 16 + 4 * compatible.count
        var box = Data([0, 0, 0, UInt8(size)]) + Data("ftyp\(major)".utf8) + Data([0, 0, 0, 0])
        for brand in compatible { box += Data(brand.utf8) }

        #expect(ImageType(signatureOf: box + Data(count: 100)) == expected)
    }

    /// A TIFF (#164) is judged by its header: the byte order ("II" or "MM") and the number 42, or
    /// 43 for a BigTIFF, in that byte order. Anything else with a TIFF's first bytes is not.
    @Test(arguments: [
        ([0x49, 0x49, 0x2A, 0x00], ImageType?.some(.tiff)),
        ([0x4D, 0x4D, 0x00, 0x2A], .tiff),
        ([0x49, 0x49, 0x2B, 0x00], .tiff),
        ([0x4D, 0x4D, 0x00, 0x2B], .tiff),
        ([0x49, 0x49, 0x00, 0x2A], nil),
        ([0x4D, 0x4D, 0x2A, 0x00], nil),
        ([0x49, 0x4D, 0x2A, 0x00], nil),
        ([0x49, 0x49, 0x2C, 0x00], nil),
    ] as [([UInt8], ImageType?)])
    func aTIFFIsJudgedByItsHeader(_ header: [UInt8], _ expected: ImageType?) {
        #expect(ImageType(signatureOf: Data(header) + Data(count: 100)) == expected)
    }

    /// A GIF (#131) is judged by its signature: "GIF87a" or "GIF89a". Another version, or the
    /// signature in lowercase, is not a GIF.
    @Test(arguments: [
        ("GIF87a", .gif),
        ("GIF89a", .gif),
        ("GIF88a", nil),
        ("gif89a", nil),
        ("GIF89", nil),
    ] as [(String, Optional<ImageType>)])
    func aGIFIsJudgedByItsSignature(_ signature: String, _ expected: Optional<ImageType>) {
        #expect(ImageType(signatureOf: Data(signature.utf8) + Data(count: 100)) == expected)
        #expect(ImageType(signatureOf: Data(signature.utf8)) == expected)
    }

    /// A JPEG with a HEIC name is judged by its bytes too.
    @Test func aJPEGWithAHEICNameKeepsItsFormat() async throws {
        try await withTemporaryFolder { folder in
            let file = try write(Fixture.photoJPEG, named: "wrong.heic", in: folder)
            let pasteboard = FakePasteboard(files: [file])

            _ = await automatic(optimizer(pasteboard, copies: ShrunkCopyStore(directory: folder.appending(path: "Copies"))))

            #expect(await pasteboard.imageType == .jpeg)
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

/// Answers the fast tier and the full search for `hdr` with `answer`, or the fast tier with
/// `fast` when set; shrinks every other image as the real engine does.
struct HDRFileEngine: Engine {
    let hdr: Data
    let answer: OptimizeOutcome
    var fast: OptimizeOutcome?

    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?, shrinkHDR: Bool,
        pureRustPNG: Bool, ownPNGQuantizer: Bool, pureRustJPEG: Bool
    ) async throws(EngineFailure) -> OptimizeOutcome {
        // Off, the engine blanks an HDR image in place, as its fast tier does (#171).
        guard image == hdr else {
            return try await LocalEngine().optimize(
                image, quality: quality, metadata: metadata, budget: budget, shrinkHDR: shrinkHDR, pureRustPNG: pureRustPNG,
                ownPNGQuantizer: ownPNGQuantizer, pureRustJPEG: pureRustJPEG
            )
        }
        return shrinkHDR ? answer : fast ?? answer
    }

    func optimizeFast(_ image: Data, metadata: MetadataPolicy, pureRustPNG: Bool) async throws(EngineFailure) -> OptimizeOutcome {
        image == hdr ? fast ?? answer : try await LocalEngine().optimizeFast(image, metadata: metadata, pureRustPNG: pureRustPNG)
    }

    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy,
        pureRustPNG: Bool, ownPNGQuantizer: Bool, pureRustWebP: Bool, pureRustJPEG: Bool
    ) async throws(EngineFailure) -> Data {
        fatalError("not used")
    }

    func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage {
        fatalError("not used")
    }
}
