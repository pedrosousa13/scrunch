import Foundation
@testable import ScrunchCore
import ScrunchDecoderProtocol
import Testing

/// Convert to WebM (#130) on a video result's capsule: the run's original video goes to the
/// helper through a file handle, and the WebM (AV1 and Opus) comes back through another. The
/// WebM is saved as a conversion is (#159, #122), as a GIF of a video is (#126): in place,
/// beside the original under the .webm extension, with the original in its backup; in the output
/// folder, as a new file in place of the run's. Undo and History's Restore put the original back
/// and remove the WebM. Cancel leaves no WebM. It never runs on its own: only from the menu.
@Suite struct VideoToWebMTests {
    /// A movie's first bytes, then filler: the app reads only the signature.
    private static let movie = Data([0, 0, 0, 20]) + Data("ftypqt  ".utf8) + Data([0, 0, 0, 0]) + Data("qt  ".utf8)
        + Data(repeating: 7, count: 5_000)
    private static let shrunk = Data(repeating: 3, count: 2_000)

    private struct Drop {
        let file: URL
        let backups: BackupStore
        let history: HistoryStore
        let result: DroppedFileShrinker.Result
        let converter: VideoConverter
    }

    /// Drops `Clip.mov` in `folder` on the shrinker, at Smallest, and makes the capsule's
    /// converter for it.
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
            quality: .smallest, metadata: MetadataPolicy(), encoders: EncoderSwitches(), keepFileAttributes: true,
            destination: destination
        )).value
        let converter = VideoConverter(
            source: try #require(result.videoSource), backups: backups, engine: engine, keepFileAttributes: true,
            history: history
        )
        return Drop(file: file, backups: backups, history: history, result: result, converter: converter)
    }

    /// In place, the shrunk MOV gives way to `Clip.webm`, made from the original video at the
    /// run's preset; Undo puts the original MOV back and removes the WebM.
    @Test func aMOVConvertedToWebMInPlaceIsSavedBesideItAndUndoPutsTheOriginalBack() async throws {
        try await withTemporaryFolder { folder in
            let engine = GIFEngine()
            let drop = try await drop(in: folder, engine: engine)
            let webm = folder.appending(path: "Clip.webm")
            // Nothing runs on its own: the run only shrank the MOV.
            #expect(engine.webmRequests.isEmpty)

            let result = await drop.converter.convert(to: .webm)

            #expect(result == .converted(
                before: Self.movie.count, after: GIFEngine.webm.count, from: .mov, to: .webm, dimensions: nil
            ))
            #expect(try Data(contentsOf: webm) == GIFEngine.webm)
            #expect(!FileManager.default.fileExists(atPath: drop.file.path))
            let request = try #require(engine.webmRequests.first)
            #expect(request.input == Self.movie)
            #expect(request.type == .mov)
            #expect(request.quality == .smallest)
            #expect(engine.gifRequests.isEmpty)
            await drop.history.finishWrites()
            let entry = try #require(await drop.history.pruneAndList().first)
            #expect(entry.optimizedType == .webm)
            #expect(entry.optimizedSize == GIFEngine.webm.count)
            #expect(result.convertedFormat == nil)

            let undo = await drop.history.undo(drop.result.userFileRuns, to: FakePasteboard(files: [])) { false }

            #expect(undo == .restoredInFile)
            #expect(try Data(contentsOf: drop.file) == Self.movie)
            #expect(!FileManager.default.fileExists(atPath: webm.path))
        }
    }

    /// A video the run left as it is: the WebM is saved beside it, the original in a backup of
    /// its own, and History's Restore puts the original back and removes the WebM.
    @Test func historyRestorePutsTheOriginalBackAndRemovesTheWebM() async throws {
        try await withTemporaryFolder { folder in
            let engine = GIFEngine(shrinks: false)
            let drop = try await drop(in: folder, engine: engine)
            let webm = folder.appending(path: "Clip.webm")

            #expect(await drop.converter.convert(to: .webm) == .converted(
                before: Self.movie.count, after: GIFEngine.webm.count, from: .mov, to: .webm, dimensions: nil
            ))
            #expect(try Data(contentsOf: webm) == GIFEngine.webm)
            #expect(!FileManager.default.fileExists(atPath: drop.file.path))
            await drop.history.finishWrites()
            let entry = try #require(await drop.history.pruneAndList().first)

            let restore = await drop.history.copyOriginal(
                of: entry, keepFileAttributes: true, to: FakePasteboard(files: [])
            )

            #expect(restore == .restoredInFile)
            #expect(try Data(contentsOf: drop.file) == Self.movie)
            #expect(!FileManager.default.fileExists(atPath: webm.path))
        }
    }

    /// In the output folder (#109), the WebM takes the run's new MOV's place there; the original
    /// was never changed, and Undo deletes the WebM.
    @Test func aResultInTheOutputFolderIsReplacedByTheWebMAndUndoDeletesIt() async throws {
        try await withTemporaryFolder { folder in
            let engine = GIFEngine()
            let drop = try await drop(in: folder, engine: engine, intoOutputFolder: true)
            let output = folder.appending(path: "Out")

            let result = await drop.converter.convert(to: .webm)

            #expect(result == .converted(
                before: Self.movie.count, after: GIFEngine.webm.count, from: .mov, to: .webm, dimensions: nil
            ))
            #expect(folders(in: output) == ["Clip.webm"])
            #expect(try Data(contentsOf: drop.file) == Self.movie)

            await drop.history.finishWrites()
            let undo = await drop.history.undo(drop.result.userFileRuns, to: FakePasteboard(files: [])) { false }

            #expect(undo == .restoredInFile)
            #expect(folders(in: output).isEmpty)
            #expect(try Data(contentsOf: drop.file) == Self.movie)
        }
    }

    /// Cancel while the helper makes the WebM: nothing is written, the shrunk MOV stays, the
    /// original is untouched in its backup, and no part of the WebM is left anywhere.
    @Test func cancelLeavesNoPartialWebMAndTheOriginalUntouched() async throws {
        try await withTemporaryFolder { folder in
            let engine = GIFEngine(waitsForCancel: true)
            let drop = try await drop(in: folder, engine: engine)

            let run = Task { await drop.converter.convert(to: .webm) }
            await engine.gifStarted()
            run.cancel()

            #expect(await run.value == .notConverted)
            #expect(try Data(contentsOf: drop.file) == Self.shrunk)
            #expect(folders(in: folder).filter { $0.hasPrefix("Clip") } == ["Clip.mov"])
            #expect(!FileManager.default.fileExists(atPath: try #require(engine.gifOutputPath)))
            let backup = try #require(drop.result.userFileRuns.first?.backup)
            #expect(try Data(contentsOf: try #require(drop.backups.originalCopyURL(of: backup))) == Self.movie)
        }
    }

    /// A video longer than 60 s has no GIF, but still converts to WebM.
    @Test func aVideoLongerThanSixtySecondsIsOfferedWebMOnly() async throws {
        try await withTemporaryFolder { folder in
            let engine = GIFEngine(duration: 61)
            let drop = try await drop(in: folder, engine: engine)
            let source = try #require(drop.result.videoSource)
            #expect(source.convertFormats == [.webm])

            #expect(await drop.converter.convert(to: .gif) == .notConverted)
            #expect(await drop.converter.convert(to: .webm) == .converted(
                before: Self.movie.count, after: GIFEngine.webm.count, from: .mov, to: .webm, dimensions: nil
            ))
        }
    }
}

/// Which video results the capsule's Convert menu offers WebM (#130): any video shrunk or left
/// as it is, however long, dropped or sent as a file; never a copied video, and never after a
/// run that gave no result.
@Suite struct ConvertToWebMOfferTests {
    private let facts = VideoFacts(duration: 600, isHDR: false, hasAudio: true, width: 1920, height: 1080)

    @Test func aVideoShrunkOrLeftAsItIsIsOfferedWebMAndOneWithNoResultIsNot() {
        #expect(VideoSource.offersConvertToWebM(duration: 0.5, outcome: .replaced(before: 5_000, after: 2_000)))
        #expect(VideoSource.offersConvertToWebM(duration: 3_600, outcome: .replaced(before: 5_000, after: 2_000)))
        #expect(VideoSource.offersConvertToWebM(duration: 10, outcome: .unchanged(size: 5_000, reason: .alreadyOptimal)))
        #expect(VideoSource.offersConvertToWebM(duration: 10, outcome: .unchanged(size: 5_000, reason: .hdr)))
        #expect(!VideoSource.offersConvertToWebM(duration: 0, outcome: .replaced(before: 5_000, after: 2_000)))
        #expect(!VideoSource.offersConvertToWebM(duration: .nan, outcome: .replaced(before: 5_000, after: 2_000)))
        #expect(!VideoSource.offersConvertToWebM(duration: 10, outcome: .failed(reason: "the helper crashed")))
        #expect(!VideoSource.offersConvertToWebM(duration: 10, outcome: .cancelled))
        #expect(!VideoSource.offersConvertToWebM(duration: 10, outcome: .skipped(.fileNotAvailable)))
    }

    /// The menu lists GIF first, then WebM, each only when offered; a copied video gets neither.
    @Test func theMenuListsWhatIsOffered() {
        let shrunk = ClipboardOutcome.replaced(before: 5_000, after: 2_000)
        let short = VideoFacts(duration: 30, isHDR: false, hasAudio: true, width: 1920, height: 1080)
        #expect(VideoSource.Offers(facts: short, outcome: shrunk).convertFormats == [.gif, .webm])
        #expect(VideoSource.Offers(facts: facts, outcome: shrunk).convertFormats == [.webm])
        #expect(VideoSource.Offers(facts: short, outcome: shrunk, offersConvert: false).convertFormats.isEmpty)
        #expect(VideoSource.Offers(facts: facts, outcome: .cancelled).convertFormats.isEmpty)
        #expect(ResultCapsule.convertFormats(from: .mov) == [.gif, .webm])
        #expect(ResultCapsule.convertMenuTitle(for: .webm) == "WebM (AV1)")
        #expect(ResultCapsule.convertMenuTitle(for: .gif) == "GIF")
    }
}
