import Foundation
@testable import ScrunchCore
import Testing

/// The capsule's Crop menu (#118): each ratio keeps the largest centred part of the image with
/// that ratio.
@Suite struct CropTests {
    @Test func theMenuOffersFourRatios() {
        #expect(CropRatio.allCases.map(\.label) == ["16:9", "4:3", "1:1", "9:16"])
    }

    /// 60 pixels go from the top and from the bottom.
    @Test func a1920By1200ImageCroppedTo16By9Is1920By1080Centred() {
        let rect = CropRatio.wide.rect(in: PixelSize(width: 1920, height: 1200))

        #expect(rect == PixelRect(x: 0, y: 60, width: 1920, height: 1080))
    }

    /// 420 pixels go from the left and from the right.
    @Test func a1920By1080ImageCroppedTo1By1Is1080By1080Centred() {
        let rect = CropRatio.square.rect(in: PixelSize(width: 1920, height: 1080))

        #expect(rect == PixelRect(x: 420, y: 0, width: 1080, height: 1080))
    }

    @Test func anImageThatHasTheRatioAlreadyIsNotCropped() {
        #expect(CropRatio.wide.rect(in: PixelSize(width: 1920, height: 1080)) == nil)
    }

    @Test func a9By16CropOfALandscapeImageKeepsItsFullHeight() {
        let rect = CropRatio.tall.rect(in: PixelSize(width: 1920, height: 1080))

        // 1080 × 9 / 16 = 607.5, rounded to 608.
        #expect(rect == PixelRect(x: 656, y: 0, width: 608, height: 1080))
    }
}

/// The capsule's Crop menu (#118) on a run's result, through the same `ResultDownscaler` as the
/// minus button (#116), with the real engine.
@Suite struct CropResultTests {
    private let settings = ResultDownscaler.Settings(
        metadata: MetadataPolicy(), pureRustPNG: false, ownPNGQuantizer: false, pureRustJPEG: false, keepFileAttributes: true
    )

    /// A clipboard run on `Fixture.photoJPEG`, 256 × 192 (4:3), and the capsule's downscaler.
    private func clipboardRun() async throws -> (FakePasteboard, OriginalKeeper, ResultDownscaler) {
        let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)
        let original = OriginalKeeper(pasteboard: pasteboard)
        _ = await ClipboardOptimizer(
            pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), original: original, metadata: MetadataPolicy()
        ).run(quality: .balanced)
        let source = try #require(original.downscaleSource)
        let downscaler = ResultDownscaler(source: source, target: .clipboard(original), engine: LocalEngine(), settings: settings)
        return (pasteboard, original, downscaler)
    }

    private func shownSize(_ image: Data?) async throws -> PixelSize {
        try await LocalEngine().shownSize(of: try #require(image))
    }

    @Test func aCropPutsTheCroppedResultOnTheClipboardAndUndoPutsTheOriginalBack() async throws {
        let (pasteboard, original, downscaler) = try await clipboardRun()

        let cropped = try #require(await downscaler.crop(to: .wide))

        let image = try #require(await pasteboard.image)
        #expect(try await shownSize(image) == PixelSize(width: 256, height: 144))
        #expect((cropped.width, cropped.height) == (256, 144))
        #expect(cropped.size == image.count)
        #expect(cropped.originalSize == Fixture.photoJPEG.count)
        #expect(cropped.canDownscale)
        #expect(await pasteboard.imageType == .jpeg)
        #expect(await original.restore())
        #expect(await pasteboard.image == Fixture.photoJPEG)
    }

    /// A press after a crop keeps the crop: 75% of 256 × 144.
    @Test func aDownscaleAfterACropKeepsTheRatio() async throws {
        let (pasteboard, _, downscaler) = try await clipboardRun()

        _ = try #require(await downscaler.crop(to: .wide))
        let pressed = try #require(await downscaler.press())

        #expect((pressed.width, pressed.height) == (192, 108))
        #expect(try await shownSize(await pasteboard.image) == PixelSize(width: 192, height: 108))
    }

    /// A crop after a press keeps the press's share: 75% of the original's 192 × 192 square.
    @Test func aCropAfterADownscaleKeepsTheSizeShare() async throws {
        let (pasteboard, _, downscaler) = try await clipboardRun()

        _ = try #require(await downscaler.press())
        let cropped = try #require(await downscaler.crop(to: .square))

        #expect((cropped.width, cropped.height) == (144, 144))
        #expect(try await shownSize(await pasteboard.image) == PixelSize(width: 144, height: 144))
    }

    /// The photo is 4:3 already; after a 16:9 crop, 16:9 again is what it has.
    @Test func pickingTheRatioTheResultHasChangesNothing() async throws {
        let (pasteboard, _, downscaler) = try await clipboardRun()
        let result = await pasteboard.image

        #expect(await downscaler.crop(to: .standard) == nil)
        #expect(await pasteboard.image == result)

        _ = try #require(await downscaler.crop(to: .wide))
        let cropped = await pasteboard.image
        #expect(await downscaler.crop(to: .wide) == nil)
        #expect(await pasteboard.image == cropped)
    }

    /// After a crop to another ratio, the original's own ratio, 4:3, takes the crop away: the
    /// original, uncropped, at the press's share, 75% of 256 × 192.
    @Test func pickingTheOriginalsRatioAfterACropGivesTheUncroppedOriginalAtTheSizeShare() async throws {
        let (pasteboard, _, downscaler) = try await clipboardRun()

        _ = try #require(await downscaler.press())
        _ = try #require(await downscaler.crop(to: .wide))
        let uncropped = try #require(await downscaler.crop(to: .standard))

        #expect((uncropped.width, uncropped.height) == (192, 144))
        #expect(try await shownSize(await pasteboard.image) == PixelSize(width: 192, height: 144))
    }

    /// A dropped file's result is cropped in its file, and Undo puts the original back in it.
    @Test func aDroppedFileIsCroppedInItsFileAndUndoPutsTheOriginalBack() async throws {
        try await withTemporaryFolder { folder in
            let backups = BackupStore(directory: folder.appending(path: "Store/Backups"))
            let history = HistoryStore(
                directory: folder.appending(path: "Store/History"),
                limits: HistoryLimits(retention: .sevenDays, maximumSize: 500_000_000), backups: backups,
                copies: ShrunkCopyStore(directory: folder.appending(path: "Store/Copies"))
            )
            let file = folder.appending(path: "Photo.png")
            try Fixture.compressible.write(to: file)
            let shrinker = DroppedFileShrinker(engine: LocalEngine(), backups: backups, history: history)
            let result = await shrinker.enqueue([file], quality: .balanced, metadata: MetadataPolicy()).value
            let source = try #require(result.downscaleSource)
            let downscaler = ResultDownscaler(
                source: source, target: .file(backups, result.userFileRuns[0].backup), engine: LocalEngine(), settings: settings
            )

            let cropped = try #require(await downscaler.crop(to: .tall))

            // The fixture is 64 × 64: 9:16 keeps 36 × 64.
            let written = try Data(contentsOf: file)
            #expect(written.count == cropped.size)
            #expect(try await shownSize(written) == PixelSize(width: 36, height: 64))
            let undo = await history.undo(result.userFileRuns, keepFileAttributes: true, to: FakePasteboard(png: nil)) { false }
            #expect(undo == .restoredInFile)
            #expect(try Data(contentsOf: file) == Fixture.compressible)
        }
    }
}
