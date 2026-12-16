import Foundation
@testable import ScrunchCore
import ScrunchDecoderProtocol
import Synchronization
import Testing

/// Convert to GIF (#126) on a video result's capsule: the run's original video goes to the
/// helper through a file handle, and the GIF comes back through another. The GIF is saved as a
/// conversion is (#159, #122): in place, beside the original under the .gif extension, with the
/// original in its backup; in the output folder, as a new file that takes the run's new file's
/// place. Undo puts the original back and removes the GIF. Cancel leaves no GIF.
@Suite struct VideoToGIFTests {
    /// A movie's first bytes, then filler: the app reads only the signature.
    private static let movie = Data([0, 0, 0, 20]) + Data("ftypqt  ".utf8) + Data([0, 0, 0, 0]) + Data("qt  ".utf8)
        + Data(repeating: 7, count: 5_000)
    private static let shrunk = Data(repeating: 3, count: 2_000)
    private static let gif = Data("GIF89a".utf8) + Data(repeating: 5, count: 900)

    private struct Drop {
        let file: URL
        let history: HistoryStore
        let result: DroppedFileShrinker.Result
        let converter: VideoConverter
    }

    private func drop(
        in folder: URL, engine: GIFEngine, intoOutputFolder: Bool = false
    ) async throws -> Drop {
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
        let converter = try #require(VideoConverter(
            for: result, backups: backups, engine: engine, keepFileAttributes: true, history: history
        ))
        return Drop(file: file, history: history, result: result, converter: converter)
    }

    /// In place, the shrunk MOV gives way to `Clip.gif`, made from the original video at the
    /// run's preset; Undo puts the original MOV back and removes the GIF.
    @Test func aDroppedMOVConvertedToGIFInPlaceIsSavedBesideItAndUndoPutsTheOriginalBack() async throws {
        try await withTemporaryFolder { folder in
            let engine = GIFEngine()
            let drop = try await drop(in: folder, engine: engine)
            let gif = folder.appending(path: "Clip.gif")
            #expect(try Data(contentsOf: drop.file) == Self.shrunk)
            #expect(drop.converter.runResultFormat == .mov)
            #expect(ResultCapsule.convertFormats(from: drop.converter.runResultFormat) == [.gif])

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

    /// Cancel while the helper makes the GIF: nothing is written, the shrunk MOV stays, and no
    /// part of the GIF is left anywhere in the folder.
    @Test func cancelLeavesNoPartialGIF() async throws {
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

    /// Only GIF: a video converts to no other format.
    @Test func aVideoConvertsOnlyToGIF() async throws {
        try await withTemporaryFolder { folder in
            let engine = GIFEngine()
            let drop = try await drop(in: folder, engine: engine)

            #expect(await drop.converter.convert(to: .webp) == .notConverted)
            #expect(engine.gifRequests.isEmpty)
        }
    }
}

/// Shrinks videos into `VideoToGIFTests.shrunk`'s bytes and converts them to a GIF, through the
/// file handles, as the helper does.
final class GIFEngine: Engine, @unchecked Sendable {
    struct Request: Sendable {
        let input: Data
        let type: ImageType
        let quality: QualityPreset
    }

    private static let shrunk = Data(repeating: 3, count: 2_000)
    private static let gif = Data("GIF89a".utf8) + Data(repeating: 5, count: 900)

    private let waitsForCancel: Bool
    private let failure: EngineFailure?
    private let received = Mutex<(requests: [Request], outputPath: String?)>(([], nil))
    private let started = AsyncStream<Void>.makeStream()

    init(waitsForCancel: Bool = false, failure: EngineFailure? = nil) {
        self.waitsForCancel = waitsForCancel
        self.failure = failure
    }

    var gifRequests: [Request] { received.withLock { $0.requests } }
    /// The path of the file the GIF went into, when the engine could find it.
    var gifOutputPath: String? { received.withLock { $0.outputPath } }

    /// Returns once a conversion has started.
    func gifStarted() async {
        var iterator = started.stream.makeAsyncIterator()
        _ = await iterator.next()
    }

    func shrinkVideo(
        input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset, metadata: MetadataPolicy
    ) async throws(EngineFailure) -> VideoOutcome {
        try? output.write(contentsOf: Self.shrunk)
        return .shrunk(VideoResult(
            size: Self.shrunk.count, codec: "hvc1", scores: [95], duration: 3, width: 1920, height: 1080, hasAudio: true
        ))
    }

    func convertVideoToGIF(
        input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset
    ) async throws(EngineFailure) -> Int {
        let data = (try? input.readToEnd()) ?? Data()
        let path = Self.path(of: output)
        received.withLock {
            $0.requests.append(Request(input: data, type: type, quality: quality))
            $0.outputPath = path
        }
        if let failure { throw failure }
        if waitsForCancel {
            // Part of the GIF is written, as when the helper is part way through.
            try? output.write(contentsOf: Self.gif.prefix(10))
            started.continuation.yield()
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
            throw .cancelled
        }
        try? output.write(contentsOf: Self.gif)
        return Self.gif.count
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
