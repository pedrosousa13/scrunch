import Foundation
import ScrunchCore
import Testing

@Suite struct RestoreOriginalTests {
    /// Shrinks any image to 10 bytes in the full search.
    private let shrinks = TwoTierEngine(fast: .unchanged(.alreadyOptimal), final: .changed(Data(repeating: 1, count: 10), transparent: false))

    @Test func restorePutsTheExactOriginalBackOnTheClipboard() async {
        let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)
        let original = OriginalKeeper(pasteboard: pasteboard)
        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: shrinks, original: original, metadata: MetadataPolicy()).run(quality: .balanced)
        #expect(await original.canRestore)

        let restored = await original.restore()

        #expect(restored)
        #expect(await pasteboard.image == Fixture.photoJPEG)
        #expect(await pasteboard.imageType == .jpeg)
        #expect(await pasteboard.types == [["public.jpeg", ClipboardPolicy.markerType]])
    }

    @Test func restorePutsBackEveryTypeOfTheOriginalByteForByte() async {
        let item = [
            PasteboardEntry(type: "public.png", data: Fixture.compressible),
            PasteboardEntry(type: "public.tiff", data: Data("tiff of the same image".utf8)),
            PasteboardEntry(type: "public.utf8-plain-text", data: Data("caption".utf8)),
        ]
        let pasteboard = FakePasteboard(item: item)
        let original = OriginalKeeper(pasteboard: pasteboard)
        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: shrinks, original: original, metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await original.restore())

        #expect(await pasteboard.contents == [item + [PasteboardEntry(type: ClipboardPolicy.markerType, data: Data())]])
    }

    @Test func aNewCopyDropsAMultiTypeOriginal() async {
        let pasteboard = FakePasteboard(item: [
            PasteboardEntry(type: "public.png", data: Fixture.compressible),
            PasteboardEntry(type: "public.tiff", data: Data("tiff".utf8)),
        ])
        let original = OriginalKeeper(pasteboard: pasteboard)
        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: shrinks, original: original, metadata: MetadataPolicy()).run(quality: .balanced)

        await pasteboard.copy(Fixture.minimal)

        #expect(await !original.restore())
        #expect(await pasteboard.png == Fixture.minimal)
    }

    @Test func anOriginalThatCannotBeReadWholeLeavesNothingToRestore() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)
        await pasteboard.makeATypeUnreadable()
        let original = OriginalKeeper(pasteboard: pasteboard)

        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: shrinks, original: original, metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await !original.canRestore)
        #expect(await !original.restore())
    }

    @Test func aChangeCountPastScrunchsWriteDropsTheOriginalAtOnce() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)
        let original = OriginalKeeper(pasteboard: pasteboard)
        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: shrinks, original: original, metadata: MetadataPolicy()).run(quality: .balanced)
        let written = await pasteboard.changeCount

        #expect(original.keepsOriginal(atChangeCount: written))
        #expect(!original.keepsOriginal(atChangeCount: written + 1))
        // Dropped, not just hidden: the count Scrunch wrote at no longer finds it either.
        #expect(!original.keepsOriginal(atChangeCount: written))
        #expect(await !original.canRestore)
    }

    @Test func aNewCopyEndsRestoreAndRestoreLeavesItAlone() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)
        let original = OriginalKeeper(pasteboard: pasteboard)
        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: shrinks, original: original, metadata: MetadataPolicy()).run(quality: .balanced)

        await pasteboard.copy(Fixture.minimal)

        #expect(await !original.canRestore)
        #expect(await !original.restore())
        #expect(await pasteboard.png == Fixture.minimal)
    }

    @Test func aRunThatDidNotShrinkTheImageLeavesNothingToRestore() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)
        let original = OriginalKeeper(pasteboard: pasteboard)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: Unchanged(reason: .alreadyOptimal), original: original, metadata: MetadataPolicy())
            .run(quality: .balanced)

        #expect(outcome == .unchanged(size: Fixture.compressible.count, reason: .alreadyOptimal))
        #expect(await !original.canRestore)
        #expect(await !original.restore())
        #expect(await pasteboard.writeCount == 0)
    }

    @Test func afterANewCopyThatIsNotShrunkThereIsNothingToRestore() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)
        let original = OriginalKeeper(pasteboard: pasteboard)
        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: shrinks, original: original, metadata: MetadataPolicy()).run(quality: .balanced)
        await pasteboard.copy(Fixture.minimal)

        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: Unchanged(reason: .alreadyOptimal), original: original, metadata: MetadataPolicy())
            .run(quality: .balanced)

        #expect(await !original.canRestore)
        #expect(await pasteboard.png == Fixture.minimal)
    }

    @Test func restoreWorksOnce() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)
        let original = OriginalKeeper(pasteboard: pasteboard)
        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: shrinks, original: original, metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await original.restore())

        #expect(await !original.canRestore)
        #expect(await !original.restore())
        #expect(await pasteboard.writeCount == 2)
    }

    @Test func restoreAlsoWorksWhenOnlyTheFastResultWasWritten() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)
        let original = OriginalKeeper(pasteboard: pasteboard)
        let fastOnly = TwoTierEngine(fast: .changed(Data(repeating: 1, count: 20), transparent: false), final: .unchanged(.alreadyOptimal))
        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: fastOnly, original: original, metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await original.restore())

        #expect(await pasteboard.png == Fixture.compressible)
    }
}
