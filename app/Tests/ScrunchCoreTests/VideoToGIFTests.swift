import Foundation
@testable import ScrunchCore
import ScrunchDecoderProtocol
import Synchronization
import Testing

/// Convert to GIF (#126) on a video result's capsule: the run's original video goes to the
/// helper through a file handle, and the GIF comes back through another. The GIF is saved as a
/// conversion is (#159, #122): in place, beside the original under the .gif extension, with the
/// original in its backup; in the output folder, as a new file that takes the run's new file's
/// place. Undo puts the original back and removes the GIF. Cancel leaves no GIF. A video the run
/// left as it is converts too, and a GIF of an HDR video says it is SDR.
@Suite struct VideoToGIFTests {
    /// A movie's first bytes, then filler: the app reads only the signature.
    private static let movie = Data([0, 0, 0, 20]) + Data("ftypqt  ".utf8) + Data([0, 0, 0, 0]) + Data("qt  ".utf8)
        + Data(repeating: 7, count: 5_000)
    private static let shrunk = Data(repeating: 3, count: 2_000)
    private static let gif = Data("GIF89a".utf8) + Data(repeating: 5, count: 900)

    private struct Drop {
        let file: URL
        let backups: BackupStore
        let history: HistoryStore
        let result: DroppedFileShrinker.Result
        let converter: VideoConverter
    }

    private func drop(
        in folder: URL, engine: GIFEngine, intoOutputFolder: Bool = false
    ) async throws -> Drop {
        let (file, backups, history, result) = try await shrink(in: folder, engine: engine, intoOutputFolder: intoOutputFolder)
        let converter = VideoConverter(
            source: try #require(result.videoSource), backups: backups, engine: engine, keepFileAttributes: true,
            history: history
        )
        return Drop(file: file, backups: backups, history: history, result: result, converter: converter)
    }

    /// Drops `Clip.mov` in `folder` on the shrinker, at Smallest.
    private func shrink(
        in folder: URL, engine: GIFEngine, intoOutputFolder: Bool = false
    ) async throws -> (URL, BackupStore, HistoryStore, DroppedFileShrinker.Result) {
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
        return (file, backups, history, result)
    }

    /// In place, the shrunk MOV gives way to `Clip.gif`, made from the original video at the
    /// run's preset; Undo puts the original MOV back and removes the GIF.
    @Test func aDroppedMOVConvertedToGIFInPlaceIsSavedBesideItAndUndoPutsTheOriginalBack() async throws {
        try await withTemporaryFolder { folder in
            let engine = GIFEngine()
            let drop = try await drop(in: folder, engine: engine)
            let gif = folder.appending(path: "Clip.gif")
            #expect(try Data(contentsOf: drop.file) == Self.shrunk)
            let source = try #require(drop.result.videoSource)
            #expect(source.type == .mov)
            #expect(source.convertFormats == [.gif, .webm])

            let result = await drop.converter.convert(to: .gif)

            #expect(result == .converted(before: Self.movie.count, after: Self.gif.count, from: .mov, to: .gif, dimensions: nil))
            #expect(try Data(contentsOf: gif) == Self.gif)
            #expect(!FileManager.default.fileExists(atPath: drop.file.path))
            // From the original video, not from the shrunk one, at the run's preset.
            let request = try #require(engine.gifRequests.first)
            #expect(request.input == Self.movie)
            #expect(request.type == .mov)
            #expect(request.quality == .smallest)
            // History's entry shows the GIF.
            await drop.history.finishWrites()
            let entry = try #require(await drop.history.pruneAndList().first)
            #expect(entry.optimizedType == .gif)
            #expect(entry.optimizedSize == Self.gif.count)
            // A GIF from a video offers no other format, and no Fit under.
            #expect(result.convertedFormat == nil)
            #expect(result.offersFitUnder == false)

            let undo = await drop.history.undo(drop.result.userFileRuns, to: FakePasteboard(files: [])) { false }

            #expect(undo == .restoredInFile)
            #expect(try Data(contentsOf: drop.file) == Self.movie)
            #expect(!FileManager.default.fileExists(atPath: gif.path))
        }
    }

    /// In the output folder (#109), the GIF takes the run's new MOV's place there; the original
    /// was never changed, and Undo deletes the GIF.
    @Test func aResultInTheOutputFolderIsReplacedByTheGIFAndUndoDeletesIt() async throws {
        try await withTemporaryFolder { folder in
            let engine = GIFEngine()
            let drop = try await drop(in: folder, engine: engine, intoOutputFolder: true)
            let output = folder.appending(path: "Out")
            #expect(folders(in: output) == ["Clip.mov"])

            let result = await drop.converter.convert(to: .gif)

            #expect(result == .converted(before: Self.movie.count, after: Self.gif.count, from: .mov, to: .gif, dimensions: nil))
            #expect(folders(in: output) == ["Clip.gif"])
            #expect(try Data(contentsOf: output.appending(path: "Clip.gif")) == Self.gif)
            #expect(try Data(contentsOf: drop.file) == Self.movie)
            #expect(engine.gifRequests.first?.input == Self.movie)

            await drop.history.finishWrites()
            let undo = await drop.history.undo(drop.result.userFileRuns, to: FakePasteboard(files: [])) { false }

            #expect(undo == .restoredInFile)
            #expect(folders(in: output).isEmpty)
            #expect(try Data(contentsOf: drop.file) == Self.movie)
        }
    }

    /// Cancel while the helper makes the GIF: nothing is written, the shrunk MOV stays, the
    /// original is untouched in its backup, and no part of the GIF is left anywhere. A second
    /// Convert after it still works.
    @Test func cancelLeavesNoPartialGIFAndTheOriginalUntouched() async throws {
        try await withTemporaryFolder { folder in
            let engine = GIFEngine(waitsForCancel: true)
            let drop = try await drop(in: folder, engine: engine)

            let run = Task { await drop.converter.convert(to: .gif) }
            await engine.gifStarted()
            run.cancel()
            let result = await run.value

            #expect(result == .notConverted)
            #expect(try Data(contentsOf: drop.file) == Self.shrunk)
            #expect(folders(in: folder).filter { $0.hasPrefix("Clip") } == ["Clip.mov"])
            #expect(!FileManager.default.fileExists(atPath: try #require(engine.gifOutputPath)))
            let backup = try #require(drop.result.userFileRuns.first?.backup)
            #expect(try Data(contentsOf: try #require(drop.backups.originalCopyURL(of: backup))) == Self.movie)
        }
    }

    /// Cancel of a video the run left as it is: the video stays as it was, with no GIF and no
    /// backup made for it.
    @Test func cancelOfAVideoLeftAsItIsLeavesItUntouched() async throws {
        try await withTemporaryFolder { folder in
            let engine = GIFEngine(shrinks: false, waitsForCancel: true)
            let drop = try await drop(in: folder, engine: engine)

            let run = Task { await drop.converter.convert(to: .gif) }
            await engine.gifStarted()
            run.cancel()

            #expect(await run.value == .notConverted)
            #expect(try Data(contentsOf: drop.file) == Self.movie)
            #expect(folders(in: folder).filter { $0.hasPrefix("Clip") } == ["Clip.mov"])
            #expect(await drop.converter.userFileRun == nil)
        }
    }

    /// Already optimal (#126): the video stays as it is, Convert to GIF is still offered, and the
    /// GIF is saved beside it, the original in a backup of its own; Undo puts it back.
    @Test func anAlreadyOptimalVideoConvertsToAGIFAndUndoPutsItBack() async throws {
        try await withTemporaryFolder { folder in
            let engine = GIFEngine(shrinks: false)
            let drop = try await drop(in: folder, engine: engine)
            #expect(drop.result.outcome == .unchanged(size: Self.movie.count, reason: .alreadyOptimal))
            #expect(drop.result.userFileRuns.isEmpty)

            let result = await drop.converter.convert(to: .gif)

            #expect(result == .converted(before: Self.movie.count, after: Self.gif.count, from: .mov, to: .gif, dimensions: nil))
            #expect(try Data(contentsOf: folder.appending(path: "Clip.gif")) == Self.gif)
            #expect(!FileManager.default.fileExists(atPath: drop.file.path))
            #expect(engine.gifRequests.first?.input == Self.movie)
            await drop.history.finishWrites()
            let entry = try #require(await drop.history.pruneAndList().first)
            #expect(entry.optimizedType == .gif)
            #expect(entry.optimizedSize == Self.gif.count)

            let run = try #require(await drop.converter.userFileRun)
            let undo = await drop.history.undo([run], to: FakePasteboard(files: [])) { false }

            #expect(undo == .restoredInFile)
            #expect(try Data(contentsOf: drop.file) == Self.movie)
            #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "Clip.gif").path))
        }
    }

    /// An HDR video left as it is converts too: its GIF is SDR, and the capsule says so.
    @Test func anHDRVideoConvertsAndTheCapsuleSaysTheGIFIsSDR() async throws {
        try await withTemporaryFolder { folder in
            let engine = GIFEngine(shrinks: false, isHDR: true)
            let drop = try await drop(in: folder, engine: engine)
            #expect(drop.result.outcome == .unchanged(size: Self.movie.count, reason: .hdr))

            let result = await drop.converter.convert(to: .gif)

            #expect(result == .converted(
                before: Self.movie.count, after: Self.gif.count, from: .mov, to: .gif, dimensions: nil, toSDR: true
            ))
            let capsule = try #require(ResultCapsule(result))
            guard case let .shrunk(_, _, _, formats, _) = capsule else {
                Issue.record("not a Shrunk capsule: \(capsule)")
                return
            }
            #expect(formats?.label == "HDR MOV → SDR GIF")
            #expect(formats?.spokenLabel == "HDR MOV to SDR GIF")
        }
    }

    /// A video longer than 60 s gets no Convert to GIF.
    @Test func aVideoLongerThanSixtySecondsIsNotOffered() async throws {
        try await withTemporaryFolder { folder in
            let (_, _, _, result) = try await shrink(in: folder, engine: GIFEngine(duration: 61))

            #expect(result.outcome == .replaced(before: Self.movie.count, after: Self.shrunk.count))
            #expect(result.videoSource?.offersConvertToGIF == false)
        }
    }

    /// The helper fails: the shrunk MOV stays as it is, and the capsule says it could not convert.
    @Test func aConversionTheHelperFailsLeavesTheVideoAsItWas() async throws {
        try await withTemporaryFolder { folder in
            let engine = GIFEngine(failure: .helperFailed("the helper crashed"))
            let drop = try await drop(in: folder, engine: engine)

            let result = await drop.converter.convert(to: .gif)

            #expect(result == .failed)
            #expect(try Data(contentsOf: drop.file) == Self.shrunk)
            #expect(folders(in: folder).filter { $0.hasPrefix("Clip") } == ["Clip.mov"])
        }
    }

    /// Only GIF and WebM (#130): a video converts to no other format.
    @Test func aVideoConvertsOnlyToGIFOrWebM() async throws {
        try await withTemporaryFolder { folder in
            let engine = GIFEngine()
            let drop = try await drop(in: folder, engine: engine)

            #expect(await drop.converter.convert(to: .webp) == .notConverted)
            #expect(engine.gifRequests.isEmpty)
        }
    }
}

/// Shrinks videos into `VideoToGIFTests.shrunk`'s bytes, converts them to a GIF or a WebM (#130),
/// writes them
/// again without audio (#127) as `silent`, and at a new size (#129) as `resized(_:)`, through the
/// file handles, as the helper does.
final class GIFEngine: Engine, @unchecked Sendable {
    struct Request: Sendable {
        let input: Data
        let type: ImageType
        let quality: QualityPreset
        /// What the video was converted to: GIF or WebM.
        var target: ImageType = .gif
        /// The video's facts, which a WebM's wait grows with.
        var facts: VideoFacts?
    }

    /// A Remove audio request (#127): the video the helper read, and what it was asked.
    struct AudioRequest: Sendable {
        let input: Data
        let type: ImageType
        let metadata: MetadataPolicy
    }

    /// A resize request (#129): the video the helper read, and what it was asked.
    struct ResizeRequest: Sendable {
        let input: Data
        let type: ImageType
        let quality: QualityPreset
        let metadata: MetadataPolicy
        let size: PixelSize
        let crop: PixelRect?
    }

    /// The video Remove audio writes.
    static let silent = Data(repeating: 4, count: 1_500)

    /// The video a resize to `size` writes: one byte for each pixel of its width.
    static func resized(_ size: PixelSize) -> Data { Data(repeating: 6, count: size.width) }

    private static let shrunk = Data(repeating: 3, count: 2_000)
    private static let gif = Data("GIF89a".utf8) + Data(repeating: 5, count: 900)
    /// The WebM a conversion writes (#130): the EBML signature, then filler.
    static let webm = Data([0x1A, 0x45, 0xDF, 0xA3]) + Data(repeating: 8, count: 700)

    private let shrinks: Bool
    private let facts: VideoFacts
    private let waitsForCancel: Bool
    private let failure: EngineFailure?
    private let received = Mutex<(requests: [Request], outputPath: String?)>(([], nil))
    private let audioReceived = Mutex<[AudioRequest]>([])
    private let resizeReceived = Mutex<[ResizeRequest]>([])
    private let started = AsyncStream<Void>.makeStream()

    /// Without `shrinks`, the video stays as it is: Already optimal, or, `isHDR`, HDR left as it
    /// is. `duration` is how long the video plays, and `hasAudio` whether it has audio.
    init(
        shrinks: Bool = true, duration: Double = 3, isHDR: Bool = false, hasAudio: Bool = true,
        waitsForCancel: Bool = false, failure: EngineFailure? = nil
    ) {
        self.shrinks = shrinks
        facts = VideoFacts(duration: duration, isHDR: isHDR, hasAudio: hasAudio, width: 1920, height: 1080)
        self.waitsForCancel = waitsForCancel
        self.failure = failure
    }

    var gifRequests: [Request] { received.withLock { $0.requests.filter { $0.target == .gif } } }
    var webmRequests: [Request] { received.withLock { $0.requests.filter { $0.target == .webm } } }
    var audioRequests: [AudioRequest] { audioReceived.withLock { $0 } }
    var resizeRequests: [ResizeRequest] { resizeReceived.withLock { $0 } }
    /// The path of the file the GIF or WebM went into, when the engine could find it.
    var gifOutputPath: String? { received.withLock { $0.outputPath } }

    /// Returns once a conversion has started.
    func gifStarted() async {
        var iterator = started.stream.makeAsyncIterator()
        _ = await iterator.next()
    }

    func shrinkVideo(
        input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset, metadata: MetadataPolicy
    ) async throws(EngineFailure) -> VideoOutcome {
        guard shrinks else { return .unchanged(facts.isHDR ? .hdr : .alreadyOptimal, facts) }
        try? output.write(contentsOf: Self.shrunk)
        return .shrunk(VideoResult(
            size: Self.shrunk.count, codec: "hvc1", scores: [95], duration: facts.duration, width: 1920, height: 1080,
            hasAudio: facts.hasAudio, isHDR: facts.isHDR
        ))
    }

    func removeAudio(
        input: FileHandle, output: FileHandle, type: ImageType, metadata: MetadataPolicy
    ) async throws(EngineFailure) -> Int {
        let data = (try? input.readToEnd()) ?? Data()
        audioReceived.withLock { $0.append(AudioRequest(input: data, type: type, metadata: metadata)) }
        if let failure { throw failure }
        try? output.write(contentsOf: Self.silent)
        return Self.silent.count
    }

    func resizeVideo(
        input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset, metadata: MetadataPolicy,
        size: PixelSize, crop: PixelRect?
    ) async throws(EngineFailure) -> VideoResult {
        let data = (try? input.readToEnd()) ?? Data()
        resizeReceived.withLock {
            $0.append(ResizeRequest(input: data, type: type, quality: quality, metadata: metadata, size: size, crop: crop))
        }
        if let failure { throw failure }
        if waitsForCancel {
            // Part of the video is written, as when the helper is part way through.
            try? output.write(contentsOf: Self.resized(size).prefix(10))
            started.continuation.yield()
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
            throw .cancelled
        }
        let video = Self.resized(size)
        try? output.write(contentsOf: video)
        return VideoResult(
            size: video.count, codec: "hvc1", scores: [], duration: facts.duration, width: size.width, height: size.height,
            hasAudio: facts.hasAudio
        )
    }

    func convertVideoToGIF(
        input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset
    ) async throws(EngineFailure) -> Int {
        try await convert(input: input, output: output, request: Request(input: Data(), type: type, quality: quality))
    }

    func convertVideoToWebM(
        input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset, facts: VideoFacts
    ) async throws(EngineFailure) -> Int {
        try await convert(
            input: input, output: output,
            request: Request(input: Data(), type: type, quality: quality, target: .webm, facts: facts)
        )
    }

    /// Records `request` with the video `input` holds, and writes its GIF or WebM into `output`.
    private func convert(input: FileHandle, output: FileHandle, request: Request) async throws(EngineFailure) -> Int {
        let data = (try? input.readToEnd()) ?? Data()
        let path = Self.path(of: output)
        received.withLock {
            $0.requests.append(Request(
                input: data, type: request.type, quality: request.quality, target: request.target, facts: request.facts
            ))
            $0.outputPath = path
        }
        if let failure { throw failure }
        let converted = request.target == .webm ? Self.webm : Self.gif
        if waitsForCancel {
            // Part of the file is written, as when the helper is part way through.
            try? output.write(contentsOf: converted.prefix(10))
            started.continuation.yield()
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
            throw .cancelled
        }
        try? output.write(contentsOf: converted)
        return converted.count
    }

    /// The path of the file `handle` writes to.
    private static func path(of handle: FileHandle) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(handle.fileDescriptor, F_GETPATH, &buffer) == 0 else { return nil }
        return String(cString: buffer)
    }

    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> OptimizeOutcome {
        throw .rejected("images are not this engine's")
    }

    func optimizeFast(_ image: Data, metadata: MetadataPolicy, encoders: EncoderSwitches) async throws(EngineFailure) -> OptimizeOutcome {
        throw .rejected("images are not this engine's")
    }

    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> Data {
        throw .rejected("images are not this engine's")
    }

    func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage {
        throw .rejected("images are not this engine's")
    }

    func fit(
        _ image: Data, under maxBytes: Int, as format: ImageType, quality: QualityPreset, metadata: MetadataPolicy,
        encoders: EncoderSwitches
    ) async throws(EngineFailure) -> FitOutcome {
        throw .rejected("images are not this engine's")
    }
}

/// Which video results offer Convert to GIF (#126): any video shrunk or left as it is, of at
/// most 60 s.
@Suite struct ConvertToGIFOfferTests {
    @Test func aVideoOfUpToSixtySecondsIsOfferedAndALongerOneIsNot() {
        let shrunk = ClipboardOutcome.replaced(before: 5_000, after: 2_000)
        #expect(VideoSource.offersConvertToGIF(duration: 0.5, outcome: shrunk))
        #expect(VideoSource.offersConvertToGIF(duration: 60, outcome: shrunk))
        #expect(!VideoSource.offersConvertToGIF(duration: 60.5, outcome: shrunk))
        #expect(!VideoSource.offersConvertToGIF(duration: 3_600, outcome: shrunk))
        #expect(!VideoSource.offersConvertToGIF(duration: 0, outcome: shrunk))
        #expect(!VideoSource.offersConvertToGIF(duration: .nan, outcome: shrunk))
    }

    @Test func aVideoLeftAsItIsIsOfferedAndOneWithNoResultIsNot() {
        #expect(VideoSource.offersConvertToGIF(duration: 10, outcome: .unchanged(size: 5_000, reason: .alreadyOptimal)))
        #expect(VideoSource.offersConvertToGIF(duration: 10, outcome: .unchanged(size: 5_000, reason: .hdr)))
        #expect(!VideoSource.offersConvertToGIF(duration: 10, outcome: .failed(reason: "the helper crashed")))
        #expect(!VideoSource.offersConvertToGIF(duration: 10, outcome: .cancelled))
        #expect(!VideoSource.offersConvertToGIF(duration: 10, outcome: .skipped(.fileNotAvailable)))
    }
}
