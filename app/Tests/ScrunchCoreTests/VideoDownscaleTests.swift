import Foundation
@testable import ScrunchCore
import Testing

/// The size a video result comes out at after the minus button and Crop (#129): the steps and
/// ratios of an image's (`DownscaleSteps`, `CropRatio`), with even sides, as the encoder needs.
@Suite struct VideoSizeTests {
    private let hd = PixelSize(width: 1920, height: 1080)

    @Test func oneStepOf1920By1080Is1440By810() {
        #expect(hd.videoSize(croppedTo: nil, percent: 75) == PixelSize(width: 1440, height: 810))
    }

    @Test func twoStepsOf1920By1080Are960By540() throws {
        var steps = DownscaleSteps()
        steps.press()
        let next = steps.press()
        let percent = try #require(next)

        #expect(hd.videoSize(croppedTo: nil, percent: percent) == PixelSize(width: 960, height: 540))
    }

    @Test func aSquareCropOf1920By1080Is1080By1080() {
        #expect(hd.videoSize(croppedTo: CropRatio.square.rect(in: hd), percent: 100) == PixelSize(width: 1080, height: 1080))
    }

    /// A crop after a step keeps the step's share: 75% of 1080.
    @Test func aSquareCropAtOneStepIs810By810() {
        #expect(hd.videoSize(croppedTo: CropRatio.square.rect(in: hd), percent: 75) == PixelSize(width: 810, height: 810))
    }

    /// 1000 × 500 at 75% is 750 × 375: 375 goes down to 374.
    @Test func anOddSideRoundsDownToEven() {
        #expect(PixelSize(width: 1000, height: 500).videoSize(croppedTo: nil, percent: 75) == PixelSize(width: 750, height: 374))
    }

    /// A 9:16 crop of 1920 × 1080 is 608 × 1080; at 10%, 60.8 × 108 is 60 × 108.
    @Test func aCropAtTheLastStepIsEven() {
        let size = hd.videoSize(croppedTo: CropRatio.tall.rect(in: hd), percent: 10)

        #expect(size == PixelSize(width: 60, height: 108))
    }

    @Test func aTinyVideoKeepsTwoPixelsASide() {
        #expect(PixelSize(width: 10, height: 6).videoSize(croppedTo: nil, percent: 10) == PixelSize(width: 2, height: 2))
    }
}

/// The minus button and Crop on a video result (#129): each re-encodes the run's original video
/// at the new size, through the helper, and the new file takes the result's place where it went.
/// Undo puts the original back.
@Suite struct VideoDownscaleTests {
    /// A movie's first bytes, then filler: the app reads only the signature.
    private static let movie = Data([0, 0, 0, 20]) + Data("ftypqt  ".utf8) + Data([0, 0, 0, 0]) + Data("qt  ".utf8)
        + Data(repeating: 7, count: 5_000)
    private static let shrunk = Data(repeating: 3, count: 2_000)
    private static let policy = MetadataPolicy(removeLocation: true, keepOther: true)
    private static let square = PixelRect(x: 420, y: 0, width: 1080, height: 1080)

    private struct Drop {
        let file: URL
        let history: HistoryStore
        let result: DroppedFileShrinker.Result
        let converter: VideoConverter
    }

    /// Drops `Clip.mov`, 1920 × 1080, in `folder` on the shrinker, at Smallest, with `policy`.
    private func drop(in folder: URL, engine: GIFEngine, intoOutputFolder: Bool = false) async throws -> Drop {
        let backups = BackupStore(directory: folder.appending(path: "Store/Backups"))
        let history = HistoryStore(
            directory: folder.appending(path: "Store/History"),
            limits: HistoryLimits(retention: .sevenDays, maximumSize: 500_000_000), backups: backups,
            copies: ShrunkCopyStore(directory: folder.appending(path: "Store/Copies"))
        )
        let file = folder.appending(path: "Clip.mov")
        try Self.movie.write(to: file)
        var destination = ShrunkFileDestination.inPlace
        if intoOutputFolder {
            let output = folder.appending(path: "Out", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
            destination = .folder(bookmark: try SecurityScopedFileAccess().bookmark(for: output))
        }
        let result = await DroppedFileShrinker(engine: engine, backups: backups, history: history).enqueue([file], options: .init(
            quality: .smallest, metadata: Self.policy, encoders: EncoderSwitches(), keepFileAttributes: true,
            destination: destination
        )).value
        let converter = VideoConverter(
            source: try #require(result.videoSource), backups: backups, engine: engine, keepFileAttributes: true,
            history: history
        )
        return Drop(file: file, history: history, result: result, converter: converter)
    }

    private func size(_ width: Int, _ height: Int) -> PixelSize { PixelSize(width: width, height: height) }

    /// Two presses on a 1920 × 1080 result give 1440 × 810, then 960 × 540, each from the run's
    /// original at the run's preset; the file holds the last, History's entry its size, and Undo
    /// puts the original back.
    @Test func twoPressesGive1440By810Then960By540AndUndoPutsTheOriginalBack() async throws {
        try await withTemporaryFolder { folder in
            let engine = GIFEngine()
            let drop = try await drop(in: folder, engine: engine)
            #expect(drop.result.videoSource?.offersDownscale == true)

            let first = try #require(await drop.converter.press())
            let second = try #require(await drop.converter.press())

            #expect((first.width, first.height) == (1440, 810))
            #expect((second.width, second.height) == (960, 540))
            #expect(second.originalSize == Self.movie.count)
            #expect(second.size == GIFEngine.resized(size(960, 540)).count)
            #expect(second.canDownscale)
            #expect(engine.resizeRequests.map(\.size) == [size(1440, 810), size(960, 540)])
            #expect(engine.resizeRequests.allSatisfy { $0.input == Self.movie && $0.crop == nil })
            #expect(engine.resizeRequests.allSatisfy { $0.quality == .smallest && $0.metadata == Self.policy })
            #expect(try Data(contentsOf: drop.file) == GIFEngine.resized(size(960, 540)))
            await drop.history.finishWrites()
            let entry = try #require(await drop.history.pruneAndList().first)
            #expect(entry.optimizedSize == GIFEngine.resized(size(960, 540)).count)

            let undo = await drop.history.undo(drop.result.userFileRuns, to: FakePasteboard(files: [])) { false }

            #expect(undo == .restoredInFile)
            #expect(try Data(contentsOf: drop.file) == Self.movie)
        }
    }

    /// A crop after a press keeps the press's share, and a press after a crop keeps the crop, as
    /// for an image.
    @Test func downscaleAndCropCombine() async throws {
        try await withTemporaryFolder { folder in
            let engine = GIFEngine()
            let drop = try await drop(in: folder, engine: engine)

            _ = try #require(await drop.converter.press())
            let cropped = try #require(await drop.converter.crop(to: .square))
            let pressed = try #require(await drop.converter.press())

            #expect((cropped.width, cropped.height) == (810, 810))
            #expect((pressed.width, pressed.height) == (540, 540))
            #expect(engine.resizeRequests.map(\.crop) == [nil, Self.square, Self.square])
            #expect(engine.resizeRequests.allSatisfy { $0.input == Self.movie })
            #expect(try Data(contentsOf: drop.file) == GIFEngine.resized(size(540, 540)))
        }
    }

    /// A crop to the ratio the result has already writes nothing.
    @Test func aCropToTheRatioItHasWritesNothing() async throws {
        try await withTemporaryFolder { folder in
            let engine = GIFEngine()
            let drop = try await drop(in: folder, engine: engine)

            #expect(await drop.converter.crop(to: .wide) == nil)
            #expect(engine.resizeRequests.isEmpty)
            #expect(try Data(contentsOf: drop.file) == Self.shrunk)
        }
    }

    /// Already optimal: the first press writes over the file after a backup of its own; the
    /// next starts again from the original in that backup, and Undo puts it back.
    @Test func anAlreadyOptimalVideoIsDownscaledFromItsOriginalAndUndoPutsItBack() async throws {
        try await withTemporaryFolder { folder in
            let engine = GIFEngine(shrinks: false)
            let drop = try await drop(in: folder, engine: engine)
            #expect(drop.result.videoSource?.offersDownscale == true)

            _ = try #require(await drop.converter.press())
            _ = try #require(await drop.converter.press())

            #expect(try Data(contentsOf: drop.file) == GIFEngine.resized(size(960, 540)))
            #expect(engine.resizeRequests.map(\.input) == [Self.movie, Self.movie])
            #expect(folders(in: folder).filter { $0.hasPrefix("Clip") } == ["Clip.mov"])
            await drop.history.finishWrites()
            #expect(await drop.history.pruneAndList().count == 1)

            let run = try #require(await drop.converter.userFileRun)
            let undo = await drop.history.undo([run], to: FakePasteboard(files: [])) { false }

            #expect(undo == .restoredInFile)
            #expect(try Data(contentsOf: drop.file) == Self.movie)
        }
    }

    /// In the output folder (#109), the run's new file there takes each press; the original is
    /// never changed, and Undo deletes the new file.
    @Test func aResultInTheOutputFolderIsDownscaledThereAndUndoDeletesIt() async throws {
        try await withTemporaryFolder { folder in
            let engine = GIFEngine()
            let drop = try await drop(in: folder, engine: engine, intoOutputFolder: true)
            let output = folder.appending(path: "Out")

            _ = try #require(await drop.converter.press())

            #expect(try Data(contentsOf: output.appending(path: "Clip.mov")) == GIFEngine.resized(size(1440, 810)))
            #expect(try Data(contentsOf: drop.file) == Self.movie)

            await drop.history.finishWrites()
            let undo = await drop.history.undo(drop.result.userFileRuns, to: FakePasteboard(files: [])) { false }

            #expect(undo == .restoredInFile)
            #expect(folders(in: output).isEmpty)
        }
    }

    /// A copied video: each press puts a new copy on the clipboard in place of the last, made from
    /// the copied file; Undo puts the original clipboard back.
    @Test(arguments: [true, false])
    func aCopiedVideoIsDownscaledOnTheClipboardAndUndoPutsTheOriginalBack(_ shrinks: Bool) async throws {
        try await withTemporaryFolder { folder in
            let file = folder.appending(path: "Clip.mov")
            try Self.movie.write(to: file)
            let pasteboard = FakePasteboard(files: [file])
            let original = OriginalKeeper(pasteboard: pasteboard)
            let engine = GIFEngine(shrinks: shrinks)
            let optimizer = ClipboardOptimizer(
                pasteboard: pasteboard, engine: engine, original: original, metadata: Self.policy,
                copies: ShrunkCopyStore(directory: folder.appending(path: "Copies")), encoders: EncoderSwitches()
            )
            _ = await optimizer.runAutomatic(sourceApp: "com.apple.finder", rules: ClipboardRules(), quality: .smallest)
            let source = try #require(original.videoSource)
            #expect(source.offersDownscale)
            let converter = VideoConverter(
                source: source, backups: BackupStore(directory: folder.appending(path: "B")), engine: engine,
                keepFileAttributes: true
            )

            _ = try #require(await converter.press())
            _ = try #require(await converter.press())

            #expect(engine.resizeRequests.map(\.input) == [Self.movie, Self.movie])
            let copy = try #require(await pasteboard.files.first)
            #expect(copy != file)
            #expect(copy.lastPathComponent == "Clip.mov")
            #expect(try Data(contentsOf: copy) == GIFEngine.resized(size(960, 540)))
            #expect(try Data(contentsOf: file) == Self.movie)

            #expect(await original.restore())
            #expect(await pasteboard.files == [file])
        }
    }

    /// Cancel while the helper encodes: nothing is written, and the run's result stays.
    @Test func cancelLeavesThePreviousResult() async throws {
        try await withTemporaryFolder { folder in
            let engine = GIFEngine(waitsForCancel: true)
            let drop = try await drop(in: folder, engine: engine)

            let press = Task { await drop.converter.press() }
            await engine.gifStarted()
            press.cancel()

            #expect(await press.value == nil)
            #expect(try Data(contentsOf: drop.file) == Self.shrunk)
            #expect(folders(in: folder).filter { $0.hasPrefix("Clip") } == ["Clip.mov"])
        }
    }

    /// The helper fails: the result stays as it is.
    @Test func aPressTheHelperFailsLeavesTheResult() async throws {
        try await withTemporaryFolder { folder in
            let drop = try await drop(in: folder, engine: GIFEngine(failure: .helperFailed("the helper crashed")))

            #expect(await drop.converter.press() == nil)
            #expect(try Data(contentsOf: drop.file) == Self.shrunk)
        }
    }

    /// After a press, Remove audio and Convert to GIF, which start from the run's video, write
    /// nothing: the capsule no longer offers them.
    @Test func afterAPressNoOtherVideoActionWrites() async throws {
        try await withTemporaryFolder { folder in
            let engine = GIFEngine()
            let drop = try await drop(in: folder, engine: engine)

            _ = try #require(await drop.converter.press())

            #expect(await drop.converter.removeAudio() == .notRemoved)
            #expect(await drop.converter.convert(to: .gif) == .notConverted)
            #expect(try Data(contentsOf: drop.file) == GIFEngine.resized(size(1440, 810)))
        }
    }
}

/// Which results offer the minus button and Crop (#129): a video shrunk or left as it is, not
/// HDR, whose size the helper read.
@Suite struct VideoDownscaleOfferTests {
    private let hd = VideoFacts(duration: 10, isHDR: false, width: 1920, height: 1080)

    @Test func aVideoIsOfferedWhetherShrunkOrLeftAsItIs() {
        #expect(VideoSource.offersDownscale(facts: hd, outcome: .replaced(before: 5_000, after: 2_000)))
        #expect(VideoSource.offersDownscale(facts: hd, outcome: .unchanged(size: 5_000, reason: .alreadyOptimal)))
    }

    @Test func anHDRVideoIsNotOffered() {
        let hdr = VideoFacts(duration: 10, isHDR: true, width: 1920, height: 1080)
        #expect(!VideoSource.offersDownscale(facts: hdr, outcome: .unchanged(size: 5_000, reason: .hdr)))
        #expect(!VideoSource.offersDownscale(facts: hdr, outcome: .replaced(before: 5_000, after: 2_000)))
    }

    @Test func aVideoOfUnknownSizeIsNotOffered() {
        let unknown = VideoFacts(duration: 10, isHDR: false)
        #expect(!VideoSource.offersDownscale(facts: unknown, outcome: .replaced(before: 5_000, after: 2_000)))
    }

    @Test func anImageOrAVideoWithNoResultIsNotOffered() {
        #expect(!VideoSource.offersDownscale(facts: nil, outcome: .replaced(before: 5_000, after: 2_000)))
        #expect(!VideoSource.offersDownscale(facts: hd, outcome: .failed(reason: "the helper crashed")))
        #expect(!VideoSource.offersDownscale(facts: hd, outcome: .cancelled))
    }

    /// Keys 1 to 9 work on a video left as it is too, whose capsule says Already optimal, while
    /// it has the minus button.
    @Test func keysWorkOnAnAlreadyOptimalCapsule() {
        #expect(DownscaleKey.offers(.alreadyOptimal(size: "5 MB")))
    }
}
