import Foundation
import ScrunchCore
import Testing

@Suite struct RestoreOriginalTests {
    /// Shrinks any image to 10 bytes in the full search.
    private let shrinks = TwoTierEngine(fast: .unchanged(.alreadyOptimal), final: .changed(Data(repeating: 1, count: 10), transparent: false))

    @Test func restorePutsTheExactOriginalBackOnTheClipboard() async {
        let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)
        let original = OriginalKeeper(pasteboard: pasteboard)
        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: shrinks, clock: TestClock(), original: original, metadata: MetadataPolicy()).run(quality: .balanced)
        #expect(await original.canRestore)

        let restored = await original.restore()

        #expect(restored)
        #expect(await pasteboard.image == Fixture.photoJPEG)
        #expect(await pasteboard.imageType == .jpeg)
        #expect(await pasteboard.types == [["public.jpeg", ClipboardPolicy.markerType]])
    }

    /// The HDR lost capsule's Undo (#13): the original, with its HDR, goes back, in either tier.
    @Test func restoreAfterAnHDRLostRunPutsTheHDROriginalBack() async {
        var blanked = Fixture.photoJPEG
        blanked[blanked.count - 3] ^= 0xFF
        for engine in [
            TwoTierEngine(fast: .hdrFlattened(blanked), final: .hdrFlattened(blanked)),
            TwoTierEngine(fast: .unchanged(.alreadyOptimal), final: .hdrFlattened(blanked)),
        ] {
            let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)
            let original = OriginalKeeper(pasteboard: pasteboard)
            let outcome = await ClipboardOptimizer(
                pasteboard: pasteboard, engine: engine, clock: TestClock(), original: original, metadata: MetadataPolicy()
            ).run(quality: .balanced)
            #expect(outcome == .hdrFlattened(size: Fixture.photoJPEG.count))
            #expect(await pasteboard.image == blanked)

            #expect(await original.restore())

            #expect(await pasteboard.image == Fixture.photoJPEG)
            #expect(await pasteboard.imageType == .jpeg)
        }
    }

    @Test func restorePutsBackEveryTypeOfTheOriginalByteForByte() async {
        let item = [
            PasteboardEntry(type: "public.png", data: Fixture.compressible),
            PasteboardEntry(type: "public.tiff", data: Data("tiff of the same image".utf8)),
            PasteboardEntry(type: "public.utf8-plain-text", data: Data("caption".utf8)),
        ]
        let pasteboard = FakePasteboard(item: item)
        let original = OriginalKeeper(pasteboard: pasteboard)
        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: shrinks, clock: TestClock(), original: original, metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await original.restore())

        #expect(await pasteboard.contents == [item + [PasteboardEntry(type: ClipboardPolicy.markerType, data: Data())]])
    }

    @Test func aNewCopyDropsAMultiTypeOriginal() async {
        let pasteboard = FakePasteboard(item: [
            PasteboardEntry(type: "public.png", data: Fixture.compressible),
            PasteboardEntry(type: "public.tiff", data: Data("tiff".utf8)),
        ])
        let original = OriginalKeeper(pasteboard: pasteboard)
        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: shrinks, clock: TestClock(), original: original, metadata: MetadataPolicy()).run(quality: .balanced)

        await pasteboard.copy(Fixture.minimal)

        #expect(await !original.restore())
        #expect(await pasteboard.png == Fixture.minimal)
    }

    @Test func anOriginalThatCannotBeReadWholeLeavesNothingToRestore() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)
        await pasteboard.makeATypeUnreadable()
        let original = OriginalKeeper(pasteboard: pasteboard)

        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: shrinks, clock: TestClock(), original: original, metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await !original.canRestore)
        #expect(await !original.restore())
    }

    @Test func aChangeCountPastScrunchsWriteDropsTheOriginalAtOnce() async {
        let fake = FakePasteboard(png: Fixture.compressible)
        let pasteboard = StaleCountPasteboard(fake)
        let original = OriginalKeeper(pasteboard: pasteboard)
        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: shrinks, clock: TestClock(), original: original, metadata: MetadataPolicy()).run(quality: .balanced)
        #expect(await original.canRestore)

        await fake.copy(Fixture.minimal)
        #expect(await !original.canRestore)
        // Dropped, not just hidden: the count Scrunch wrote at no longer finds it either.
        await pasteboard.answer(await fake.changeCount - 1)
        #expect(await !original.canRestore)
    }

    /// The change count a check read before Scrunch's write arrives after it: the new original stays.
    @Test func aCountReadBeforeAWriteDoesNotDropTheOriginalItKept() async {
        let fake = FakePasteboard(png: Fixture.compressible)
        let pasteboard = StaleCountPasteboard(fake)
        let original = OriginalKeeper(pasteboard: pasteboard)
        let beforeTheWrite = await fake.changeCount
        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: shrinks, clock: TestClock(), original: original, metadata: MetadataPolicy()).run(quality: .balanced)

        await pasteboard.answer(beforeTheWrite)
        #expect(await !original.canRestore)

        #expect(await original.canRestore)
    }

    /// What the Restore Original timer asks: a stale count says nothing about a newer original.
    @Test func aCountReadBeforeAWriteStillHoldsTheOriginalItKept() async {
        let fake = FakePasteboard(png: Fixture.compressible)
        let pasteboard = StaleCountPasteboard(fake)
        let original = OriginalKeeper(pasteboard: pasteboard)
        #expect(await !original.holdsOriginal)
        let beforeTheWrite = await fake.changeCount
        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: shrinks, clock: TestClock(), original: original, metadata: MetadataPolicy()).run(quality: .balanced)

        await pasteboard.answer(beforeTheWrite)
        #expect(await original.holdsOriginal)
        #expect(await original.holdsOriginal)

        await fake.copy(Fixture.minimal)
        #expect(await !original.holdsOriginal)
        #expect(await !original.canRestore)
    }

    @Test func aNewCopyEndsRestoreAndRestoreLeavesItAlone() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)
        let original = OriginalKeeper(pasteboard: pasteboard)
        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: shrinks, clock: TestClock(), original: original, metadata: MetadataPolicy()).run(quality: .balanced)

        await pasteboard.copy(Fixture.minimal)

        #expect(await !original.canRestore)
        #expect(await !original.restore())
        #expect(await pasteboard.png == Fixture.minimal)
    }

    @Test func aRunThatDidNotShrinkTheImageLeavesNothingToRestore() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)
        let original = OriginalKeeper(pasteboard: pasteboard)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: Unchanged(reason: .alreadyOptimal), clock: TestClock(), original: original, metadata: MetadataPolicy())
            .run(quality: .balanced)

        #expect(outcome == .unchanged(size: Fixture.compressible.count, reason: .alreadyOptimal))
        #expect(await !original.canRestore)
        #expect(await !original.restore())
        #expect(await pasteboard.writeCount == 0)
    }

    @Test func afterANewCopyThatIsNotShrunkThereIsNothingToRestore() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)
        let original = OriginalKeeper(pasteboard: pasteboard)
        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: shrinks, clock: TestClock(), original: original, metadata: MetadataPolicy()).run(quality: .balanced)
        await pasteboard.copy(Fixture.minimal)

        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: Unchanged(reason: .alreadyOptimal), clock: TestClock(), original: original, metadata: MetadataPolicy())
            .run(quality: .balanced)

        #expect(await !original.canRestore)
        #expect(await pasteboard.png == Fixture.minimal)
    }

    @Test func restoreWorksOnce() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)
        let original = OriginalKeeper(pasteboard: pasteboard)
        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: shrinks, clock: TestClock(), original: original, metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await original.restore())

        #expect(await !original.canRestore)
        #expect(await !original.restore())
        #expect(await pasteboard.writeCount == 2)
    }

    @Test func restoreAlsoWorksWhenOnlyTheFastResultWasWritten() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)
        let original = OriginalKeeper(pasteboard: pasteboard)
        let fastOnly = TwoTierEngine(fast: .changed(Data(repeating: 1, count: 20), transparent: false), final: .unchanged(.alreadyOptimal))
        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: fastOnly, clock: TestClock(), original: original, metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await original.restore())

        #expect(await pasteboard.png == Fixture.compressible)
    }
}

/// A `FakePasteboard` whose next change count read can be made to answer an older count, as a
/// read that started before a write and arrives after it.
actor StaleCountPasteboard: Pasteboard {
    private let fake: FakePasteboard
    private var staleAnswer: Int?

    init(_ fake: FakePasteboard) { self.fake = fake }

    /// The next change count read answers `count`.
    func answer(_ count: Int) { staleAnswer = count }

    var changeCount: Int {
        get async {
            if let stale = staleAnswer {
                staleAnswer = nil
                return stale
            }
            return await fake.changeCount
        }
    }

    func itemTypes() async -> (types: [[String]], changeCount: Int) { await fake.itemTypes() }
    func readImage() async -> ClipboardImage? { await fake.readImage() }
    func replaceImage(_ data: Data, type: ImageType, promising: PromisedFormats?, ifChangeCountIs changeCount: Int) async -> Int? {
        await fake.replaceImage(data, type: type, promising: promising, ifChangeCountIs: changeCount)
    }
    func readContents() async -> PasteboardContents? { await fake.readContents() }
    func writeContents(_ items: [[PasteboardEntry]], ifChangeCountIs changeCount: Int) async -> Int? {
        await fake.writeContents(items, ifChangeCountIs: changeCount)
    }
    func fileURLs() async -> (urls: [URL], changeCount: Int) { await fake.fileURLs() }
    func writeFile(_ file: URL, image: Data, type: ImageType, ifChangeCountIs changeCount: Int) async -> Int? {
        await fake.writeFile(file, image: image, type: type, ifChangeCountIs: changeCount)
    }
}
