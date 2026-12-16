import Foundation
@testable import ScrunchCore
import ScrunchDecoderProtocol
import Testing

/// Remove audio (#127) on a video result's capsule: the helper writes the result again without
/// its audio, through file handles, and the new file takes the result's place where it went: the
/// user file, the output folder, or the copy on the clipboard. Undo puts the original back.
@Suite struct RemoveAudioTests {
    /// A movie's first bytes, then filler: the app reads only the signature.
    private static let movie = Data([0, 0, 0, 20]) + Data("ftypqt  ".utf8) + Data([0, 0, 0, 0]) + Data("qt  ".utf8)
        + Data(repeating: 7, count: 5_000)
    private static let shrunk = Data(repeating: 3, count: 2_000)
    private static let silent = GIFEngine.silent
    private static let policy = MetadataPolicy(removeLocation: true, keepOther: true)

    private struct Drop {
        let file: URL
        let history: HistoryStore
        let result: DroppedFileShrinker.Result
        let converter: VideoConverter
    }

    /// Drops `Clip.mov` in `folder` on the shrinker, at Smallest, with `policy`.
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

    /// In place, the shrunk MOV is written again without audio, from the shrunk MOV, with the
    /// run's metadata policy; History's entry gets the new size, and Undo puts the original back.
    @Test func aShrunkMOVInPlaceLosesItsAudioAndUndoPutsTheOriginalBack() async throws {
        try await withTemporaryFolder { folder in
            let engine = GIFEngine()
            let drop = try await drop(in: folder, engine: engine)
            #expect(drop.result.videoSource?.offersRemoveAudio == true)

            let result = await drop.converter.removeAudio()

            #expect(result == .removed(before: Self.movie.count, after: Self.silent.count))
            #expect(try Data(contentsOf: drop.file) == Self.silent)
            let request = try #require(engine.audioRequests.first)
            #expect(request.input == Self.shrunk)
            #expect(request.type == .mov)
            #expect(request.metadata == Self.policy)
            await drop.history.finishWrites()
            let entry = try #require(await drop.history.pruneAndList().first)
            #expect(entry.optimizedSize == Self.silent.count)
            #expect(entry.optimizedType == .mov)

            let undo = await drop.history.undo(drop.result.userFileRuns, to: FakePasteboard(files: [])) { false }

            #expect(undo == .restoredInFile)
            #expect(try Data(contentsOf: drop.file) == Self.movie)
        }
    }

    /// In the output folder (#109), the run's new MOV there is written again without audio; the
    /// original was never changed, and Undo deletes the new file.
    @Test func aResultInTheOutputFolderLosesItsAudioAndUndoDeletesIt() async throws {
        try await withTemporaryFolder { folder in
            let engine = GIFEngine()
            let drop = try await drop(in: folder, engine: engine, intoOutputFolder: true)
            let output = folder.appending(path: "Out")

            let result = await drop.converter.removeAudio()

            #expect(result == .removed(before: Self.movie.count, after: Self.silent.count))
            #expect(folders(in: output) == ["Clip.mov"])
            #expect(try Data(contentsOf: output.appending(path: "Clip.mov")) == Self.silent)
            #expect(try Data(contentsOf: drop.file) == Self.movie)
            #expect(engine.audioRequests.first?.input == Self.shrunk)

            await drop.history.finishWrites()
            let undo = await drop.history.undo(drop.result.userFileRuns, to: FakePasteboard(files: [])) { false }

            #expect(undo == .restoredInFile)
            #expect(folders(in: output).isEmpty)
            #expect(try Data(contentsOf: drop.file) == Self.movie)
        }
    }

    /// Already optimal: the video the run left as it is is written again without audio, in
    /// place, the original in a backup of its own, and Undo puts it back.
    @Test func anAlreadyOptimalVideoLosesItsAudioAndUndoPutsItBack() async throws {
        try await withTemporaryFolder { folder in
            let engine = GIFEngine(shrinks: false)
            let drop = try await drop(in: folder, engine: engine)
            #expect(drop.result.outcome == .unchanged(size: Self.movie.count, reason: .alreadyOptimal))
            #expect(drop.result.userFileRuns.isEmpty)

            let result = await drop.converter.removeAudio()

            #expect(result == .removed(before: Self.movie.count, after: Self.silent.count))
            #expect(try Data(contentsOf: drop.file) == Self.silent)
            #expect(engine.audioRequests.first?.input == Self.movie)
            await drop.history.finishWrites()
            let entry = try #require(await drop.history.pruneAndList().first)
            #expect(entry.optimizedSize == Self.silent.count)

            let run = try #require(await drop.converter.userFileRun)
            let undo = await drop.history.undo([run], to: FakePasteboard(files: [])) { false }

            #expect(undo == .restoredInFile)
            #expect(try Data(contentsOf: drop.file) == Self.movie)
        }
    }

    /// A video longer than Convert to GIF's limit still offers Remove audio, and not the GIF.
    @Test func aLongVideoOffersRemoveAudioButNotConvertToGIF() async throws {
        try await withTemporaryFolder { folder in
            let drop = try await drop(in: folder, engine: GIFEngine(duration: 3_600))

            #expect(drop.result.videoSource?.offersRemoveAudio == true)
            #expect(drop.result.videoSource?.offersConvertToGIF == false)
        }
    }

    /// The helper fails: the shrunk MOV stays as it is, and the capsule says it could not.
    @Test func aRemovalTheHelperFailsLeavesTheVideoAsItWas() async throws {
        try await withTemporaryFolder { folder in
            let drop = try await drop(in: folder, engine: GIFEngine(failure: .helperFailed("the helper crashed")))

            #expect(await drop.converter.removeAudio() == .failed)
            #expect(try Data(contentsOf: drop.file) == Self.shrunk)
            #expect(folders(in: folder).filter { $0.hasPrefix("Clip") } == ["Clip.mov"])
        }
    }

    /// The helper writes the video, but the shrunk MOV cannot be written over: the capsule says
    /// it could not, and the file stays as it is.
    @Test func aResultThatCannotBeWrittenOverIsAFailure() async throws {
        try await withTemporaryFolder { folder in
            let drop = try await drop(in: folder, engine: GIFEngine())
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: drop.file.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: drop.file.path) }

            #expect(await drop.converter.removeAudio() == .failed)
            #expect(try Data(contentsOf: drop.file) == Self.shrunk)
        }
    }

    /// The helper writes the copied video, but its new copy cannot be saved, as a file now holds
    /// the copies' folder: the capsule says it could not, and the clipboard stays as it is.
    @Test func aCopyThatCannotBeSavedIsAFailure() async throws {
        try await withTemporaryFolder { folder in
            let file = folder.appending(path: "Clip.mov")
            try Self.movie.write(to: file)
            let pasteboard = FakePasteboard(files: [file])
            let original = OriginalKeeper(pasteboard: pasteboard)
            let engine = GIFEngine(shrinks: false)
            let copies = folder.appending(path: "Copies")
            let optimizer = ClipboardOptimizer(
                pasteboard: pasteboard, engine: engine, original: original, metadata: Self.policy,
                copies: ShrunkCopyStore(directory: copies), encoders: EncoderSwitches()
            )
            _ = await optimizer.runAutomatic(sourceApp: "com.apple.finder", rules: ClipboardRules(), quality: .smallest)
            let converter = VideoConverter(
                source: try #require(original.videoSource), backups: BackupStore(directory: folder.appending(path: "B")),
                engine: engine, keepFileAttributes: true
            )
            try FileManager.default.removeItem(at: copies)
            try Data().write(to: copies)

            #expect(await converter.removeAudio() == .failed)
            #expect(!engine.audioRequests.isEmpty)
            #expect(await pasteboard.files == [file])
        }
    }

    /// A copied MOV (#125): the copy on the clipboard is written again without audio into a new
    /// copy, which takes its place there; Undo puts the original clipboard back.
    @Test(arguments: [true, false])
    func aCopiedVideoLosesItsAudioOnTheClipboardAndUndoPutsTheOriginalBack(_ shrinks: Bool) async throws {
        try await withTemporaryFolder { folder in
            let file = folder.appending(path: "Clip.mov")
            try Self.movie.write(to: file)
            let pasteboard = FakePasteboard(files: [file])
            let original = OriginalKeeper(pasteboard: pasteboard)
            let backups = BackupStore(directory: folder.appending(path: "Store/Backups"))
            let engine = GIFEngine(shrinks: shrinks)
            let optimizer = ClipboardOptimizer(
                pasteboard: pasteboard, engine: engine, original: original, metadata: Self.policy,
                copies: ShrunkCopyStore(directory: folder.appending(path: "Copies")), encoders: EncoderSwitches()
            )
            _ = await optimizer.runAutomatic(sourceApp: "com.apple.finder", rules: ClipboardRules(), quality: .smallest)
            let source = try #require(original.videoSource)
            #expect(source.offersRemoveAudio)
            #expect(!source.offersConvertToGIF)
            let converter = VideoConverter(source: source, backups: backups, engine: engine, keepFileAttributes: true)

            let result = await converter.removeAudio()

            #expect(result == .removed(before: Self.movie.count, after: Self.silent.count))
            #expect(engine.audioRequests.first?.input == (shrinks ? Self.shrunk : Self.movie))
            #expect(engine.audioRequests.first?.metadata == Self.policy)
            let copy = try #require(await pasteboard.files.first)
            #expect(copy != file)
            #expect(copy.lastPathComponent == "Clip.mov")
            #expect(try Data(contentsOf: copy) == Self.silent)
            #expect(try Data(contentsOf: file) == Self.movie)

            #expect(await original.restore())
            #expect(await pasteboard.files == [file])
        }
    }

    /// A copied video is never offered Convert to GIF, even one short enough that a drop offers it:
    /// VideoConverter has no clipboard path for the GIF.
    @Test(arguments: [true, false])
    func aCopiedVideoIsNeverOfferedConvertToGIF(_ shrinks: Bool) async throws {
        try await withTemporaryFolder { folder in
            let dropped = try await drop(in: folder, engine: GIFEngine(shrinks: shrinks))
            #expect(dropped.result.videoSource?.offersConvertToGIF == true)

            let file = folder.appending(path: "Copied.mov")
            try Self.movie.write(to: file)
            let pasteboard = FakePasteboard(files: [file])
            let original = OriginalKeeper(pasteboard: pasteboard)
            let optimizer = ClipboardOptimizer(
                pasteboard: pasteboard, engine: GIFEngine(shrinks: shrinks), original: original,
                metadata: Self.policy, copies: ShrunkCopyStore(directory: folder.appending(path: "Copies")),
                encoders: EncoderSwitches()
            )
            _ = await optimizer.runAutomatic(sourceApp: "com.apple.finder", rules: ClipboardRules(), quality: .smallest)

            let source = try #require(original.videoSource)
            #expect(!source.offersConvertToGIF)
        }
    }

    /// A new copy after the run: nothing is written, and the clipboard is left as it is.
    @Test func aNewCopyAfterTheRunLeavesTheClipboardAlone() async throws {
        try await withTemporaryFolder { folder in
            let file = folder.appending(path: "Clip.mov")
            try Self.movie.write(to: file)
            let pasteboard = FakePasteboard(files: [file])
            let original = OriginalKeeper(pasteboard: pasteboard)
            let engine = GIFEngine()
            let optimizer = ClipboardOptimizer(
                pasteboard: pasteboard, engine: engine, original: original, metadata: Self.policy,
                copies: ShrunkCopyStore(directory: folder.appending(path: "Copies")), encoders: EncoderSwitches()
            )
            _ = await optimizer.runAutomatic(sourceApp: "com.apple.finder", rules: ClipboardRules(), quality: .smallest)
            let converter = VideoConverter(
                source: try #require(original.videoSource), backups: BackupStore(directory: folder.appending(path: "B")),
                engine: engine, keepFileAttributes: true
            )
            await pasteboard.copy(Data([1, 2, 3]))

            #expect(await converter.removeAudio() == .notRemoved)
            #expect(await pasteboard.image == Data([1, 2, 3]))
        }
    }
}

/// Which results offer Remove audio (#127): a video shrunk or left as it is that has audio.
@Suite struct RemoveAudioOfferTests {
    private let withAudio = VideoFacts(duration: 10, isHDR: false, hasAudio: true)
    private let silent = VideoFacts(duration: 10, isHDR: false, hasAudio: false)

    @Test func aVideoWithAudioIsOfferedWhetherShrunkOrLeftAsItIs() {
        #expect(VideoSource.offersRemoveAudio(facts: withAudio, outcome: .replaced(before: 5_000, after: 2_000)))
        #expect(VideoSource.offersRemoveAudio(facts: withAudio, outcome: .unchanged(size: 5_000, reason: .alreadyOptimal)))
        #expect(VideoSource.offersRemoveAudio(facts: withAudio, outcome: .unchanged(size: 5_000, reason: .hdr)))
    }

    @Test func aVideoWithoutAudioIsNotOffered() {
        #expect(!VideoSource.offersRemoveAudio(facts: silent, outcome: .replaced(before: 5_000, after: 2_000)))
        #expect(!VideoSource.offersRemoveAudio(facts: silent, outcome: .unchanged(size: 5_000, reason: .alreadyOptimal)))
    }

    @Test func anImageResultIsNotOffered() {
        #expect(!VideoSource.offersRemoveAudio(facts: nil, outcome: .replaced(before: 5_000, after: 2_000)))
        #expect(!VideoSource.offersRemoveAudio(facts: nil, outcome: .unchanged(size: 5_000, reason: .alreadyOptimal)))
    }

    @Test func aVideoWithNoResultIsNotOffered() {
        #expect(!VideoSource.offersRemoveAudio(facts: withAudio, outcome: .failed(reason: "the helper crashed")))
        #expect(!VideoSource.offersRemoveAudio(facts: withAudio, outcome: .cancelled))
    }
}

/// What the capsule shows after Remove audio (#127).
@Suite struct RemoveAudioCapsuleTests {
    /// The new size against the original's, as a shrunk result shows; no format change.
    @Test func aVideoWrittenWithoutAudioShowsItsNewSize() {
        #expect(ResultCapsule(AudioRemovalResult.removed(before: 10_000_000, after: 4_000_000)) == .shrunk(
            before: "10 MB", after: "4 MB", change: "−60%", formats: nil, dimensions: nil
        ))
    }

    @Test func aRemovalTheHelperFailedIsSkipped() {
        #expect(ResultCapsule(AudioRemovalResult.failed) == .skipped(reason: "could not remove the audio"))
    }

    /// Nothing written and nothing changed: the capsule stays as it was.
    @Test func nothingRemovedShowsNoNewCapsule() {
        #expect(ResultCapsule(AudioRemovalResult.notRemoved) == nil)
    }
}
