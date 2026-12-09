import Foundation
import ScrunchCore
import Testing

/// Fit under (#121) on the capsule: the shrunk image on the clipboard is shrunk again from its
/// original, under the size picked, with the real engine.
@Suite struct FitUnderTests {
    /// The clipboard after a shrink of `Fixture.photoJPEG`, with its original kept for Undo.
    private func shrunk() async -> (FakePasteboard, OriginalKeeper, ClipboardOptimizer, Int) {
        let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)
        let original = OriginalKeeper(pasteboard: pasteboard)
        let optimizer = ClipboardOptimizer(
            pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), original: original, metadata: MetadataPolicy(),
            shrinkHDR: true, pureRustPNG: false, ownPNGQuantizer: false, pureRustJPEG: false
        )
        guard case let .replaced(_, after, _, _, _) = await optimizer.run(quality: .balanced) else {
            Issue.record("the photo did not shrink")
            return (pasteboard, original, optimizer, 0)
        }
        return (pasteboard, original, optimizer, after)
    }

    @Test func pickingASizeWritesTheFittedResultAndUndoRestoresTheOriginal() async throws {
        let (pasteboard, original, optimizer, shrunkSize) = await shrunk()
        let limit = shrunkSize / 2

        let result = await optimizer.fit(under: limit, quality: .balanced)

        let image = try #require(await pasteboard.image)
        guard case let .fitted(before, after, fittedLimit, _, _) = result else {
            Issue.record("not fitted: \(result)")
            return
        }
        #expect(before == Fixture.photoJPEG.count)
        #expect(after == image.count)
        #expect(fittedLimit == limit)
        #expect(image.count <= limit)
        #expect(await pasteboard.imageType == .jpeg)
        #expect(ImageType(signatureOf: image) == .jpeg)

        #expect(await original.restore())

        #expect(await pasteboard.image == Fixture.photoJPEG)
    }

    /// The capsule offers Fit under for an image shrunk on the clipboard.
    @Test func aShrunkClipboardImageKeepsAnImageForFitUnder() async {
        let (_, original, _, _) = await shrunk()

        #expect(original.keepsFittableImage)
    }

    @Test func aResultAlreadyUnderTheLimitChangesNothing() async {
        let (pasteboard, original, optimizer, shrunkSize) = await shrunk()
        let writes = await pasteboard.writeCount

        let result = await optimizer.fit(under: shrunkSize, quality: .balanced)

        #expect(result == .alreadyUnder(limit: shrunkSize))
        #expect(await pasteboard.writeCount == writes)
        // Undo still puts the original back.
        #expect(await original.restore())
        #expect(await pasteboard.image == Fixture.photoJPEG)
    }

    @Test func aLimitNothingReachesLeavesTheResultAsItWas() async {
        let (pasteboard, _, optimizer, _) = await shrunk()
        let before = await pasteboard.image
        let writes = await pasteboard.writeCount

        let result = await optimizer.fit(under: 100, quality: .balanced)

        #expect(result == .doesNotFit(limit: 100))
        #expect(await pasteboard.writeCount == writes)
        #expect(await pasteboard.image == before)
    }
}
