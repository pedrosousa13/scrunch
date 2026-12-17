import AVFoundation
import Foundation
import ImageIO
import ScrunchDecoderProtocol
@testable import ScrunchDecoderService
import ScrunchEngine
import Synchronization
import Testing

/// The helper's half of Convert to GIF (#126): AVFoundation decodes the video from one file
/// handle, at the frames and size the engine's plan asks for, and hands each frame and its time
/// to the GIF encoder; the GIF goes to the other handle.
@Suite(.hardwareEncoder) struct VideoGIFTests {
    /// A folder for one test's files, deleted after it.
    private func withFolder(_ body: (URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "VideoGIFTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(folder)
    }

    /// A 3 s, 30 fps, 1920 x 1080 MOV.
    private func clip(in folder: URL) async throws -> URL {
        let input = folder.appending(path: "clip.mov")
        var options = VideoFixture.Options(frames: 90, bitRate: 8_000_000)
        options.grain = 0
        try await VideoFixture.write(to: input, options)
        return input
    }

    /// Converts `input` into a new file `out.gif` beside it, through file handles.
    private func convert(
        _ input: URL, quality: QualityPreset, encoder: VideoGIF.MakeEncoder? = nil
    ) async throws -> (size: Int, output: URL) {
        let output = input.deletingLastPathComponent().appending(path: "out.gif")
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let reading = try FileHandle(forReadingFrom: input)
        let writing = try FileHandle(forWritingTo: output)
        defer {
            try? reading.close()
            try? writing.close()
        }
        let size = if let encoder {
            try await VideoGIF.convert(input: reading, output: writing, type: .mov, quality: quality, encoder: encoder)
        } else {
            try await VideoGIF.convert(input: reading, output: writing, type: .mov, quality: quality)
        }
        return (size, output)
    }

    /// The helper decodes 45 frames of 800 x 450 at 1/15 s apart and hands them, with their
    /// times, to the encoder it made for that size and the run's preset; the encoder's GIF goes
    /// to the output.
    @Test func theHelperHandsTheEncoderTheFramesAndTimesOfThePlan() async throws {
        try await withFolder { folder in
            let input = try await clip(in: folder)
            let encoder = FakeGIFEncoder()

            let (size, output) = try await convert(input, quality: .smallest) { width, height, quality in
                encoder.start(width: width, height: height, quality: quality)
                return encoder
            }

            let made = encoder.made
            #expect(made.width == 800)
            #expect(made.height == 450)
            #expect(made.quality == .smallest)
            #expect(made.frames.count == 45)
            #expect(made.frames.allSatisfy { $0.rgba.count == 800 * 450 * 4 })
            for (index, frame) in made.frames.enumerated() {
                #expect(abs(frame.timestamp - Double(index) / 15) < 1e-6)
            }
            #expect(try Data(contentsOf: output) == FakeGIFEncoder.gif)
            #expect(size == FakeGIFEncoder.gif.count)
        }
    }

    /// With the engine's encoder, a 3 s 30 fps 1920 x 1080 video gives a GIF of 800 x 450, about
    /// 45 frames, that plays 3 s within one frame and loops forever.
    @Test func aThreeSecondFullHDVideoGivesAGIFOf800By450ThatLoopsForever() async throws {
        try await withFolder { folder in
            let input = try await clip(in: folder)

            let (size, output) = try await convert(input, quality: .balanced)

            let data = try Data(contentsOf: output)
            #expect(size == data.count)
            let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
            #expect(CGImageSourceGetType(source) as String? == "com.compuserve.gif")
            let frames = CGImageSourceGetCount(source)
            #expect((40...45).contains(frames))
            let first = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
            #expect(first[kCGImagePropertyPixelWidth] as? Int == 800)
            #expect(first[kCGImagePropertyPixelHeight] as? Int == 450)
            let file = try #require(CGImageSourceCopyProperties(source, nil) as? [CFString: Any])
            let gif = try #require(file[kCGImagePropertyGIFDictionary] as? [CFString: Any])
            #expect(gif[kCGImagePropertyGIFLoopCount] as? Int == 0)
            let duration = (0..<frames).reduce(0.0) { total, index in
                let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
                let frame = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
                return total + (frame?[kCGImagePropertyGIFUnclampedDelayTime] as? Double ?? 0)
            }
            #expect(abs(duration - 3) <= 1.0 / 15)
        }
    }

    /// Cancel (`cancelOptimize` with the request's id) stops the helper's work at the next
    /// frame: no more frames are decoded, the GIF is never finished, and nothing is written.
    @Test func cancelStopsAtTheNextFrameAndWritesNothing() async throws {
        try await withFolder { folder in
            let input = try await clip(in: folder)
            let cancellation = Cancellation()
            let encoder = FakeGIFEncoder(onFrame: { cancellation.cancel() })
            let output = folder.appending(path: "out.gif")
            FileManager.default.createFile(atPath: output.path, contents: nil)
            let reading = try FileHandle(forReadingFrom: input)
            let writing = try FileHandle(forWritingTo: output)
            defer {
                try? reading.close()
                try? writing.close()
            }

            await #expect(throws: (any Error).self) {
                try await VideoGIF.convert(
                    input: reading, output: writing, type: .mov, quality: .balanced, cancellation: cancellation
                ) { _, _, _ in encoder }
            }

            #expect(encoder.made.frames.count == 1)
            #expect(!encoder.finished)
            #expect(try Data(contentsOf: output).isEmpty)
        }
    }

    /// A file that is not a video AVFoundation reads is an error, and nothing is written.
    @Test func aFileThatIsNotAVideoIsAnErrorAndWritesNothing() async throws {
        try await withFolder { folder in
            let input = folder.appending(path: "clip.mov")
            try Data(repeating: 1, count: 4_000).write(to: input)

            await #expect(throws: (any Error).self) { try await convert(input, quality: .balanced) }

            #expect(try Data(contentsOf: folder.appending(path: "out.gif")).isEmpty)
        }
    }

    /// A video past the 60 s limit is refused as too long, not as unreadable, and a plan the
    /// engine refuses is a GIF that could not be made. Each message says so.
    @Test func aTooLongVideoAndARefusedPlanHaveTheirOwnFailures() throws {
        #expect(throws: VideoGIF.Failure.tooLong(61)) {
            try VideoGIF.plan(width: 640, height: 360, duration: 61, frameRate: 30)
        }
        #expect(VideoGIF.Failure.tooLong(60.2).message == "the video is 61 s long; a GIF is made of at most 60 s of video")

        #expect(throws: VideoGIF.Failure.cannotMakeGIF("the video has no size or no duration")) {
            try VideoGIF.plan(width: 0, height: 360, duration: 3, frameRate: 30)
        }
        #expect(VideoGIF.Failure.cannotMakeGIF("why").message == "cannot make the GIF: why")

        #expect(try VideoGIF.plan(width: 640, height: 360, duration: 60, frameRate: 30).width == 640)
    }
}

/// Records what the helper hands it, and gives `gif` back.
final class FakeGIFEncoder: VideoGIF.Encoder, @unchecked Sendable {
    struct Frame {
        let rgba: Data
        let timestamp: Double
    }

    struct Made {
        var width = 0
        var height = 0
        var quality: QualityPreset?
        var frames: [Frame] = []
    }

    static let gif = Data("GIF89a".utf8) + Data(repeating: 4, count: 300)
    private let state = Mutex(Made())
    private let isFinished = Mutex(false)
    private let onFrame: @Sendable () -> Void

    /// `onFrame` runs after each frame is taken.
    init(onFrame: @escaping @Sendable () -> Void = {}) {
        self.onFrame = onFrame
    }

    var made: Made { state.withLock { $0 } }
    /// `finish` was called.
    var finished: Bool { isFinished.withLock { $0 } }

    func start(width: Int, height: Int, quality: QualityPreset) {
        state.withLock {
            $0.width = width
            $0.height = height
            $0.quality = quality
        }
    }

    func addFrame(rgba: Data, timestamp: Double) throws {
        state.withLock { $0.frames.append(Frame(rgba: rgba, timestamp: timestamp)) }
        onFrame()
    }

    func finish() throws -> Data {
        isFinished.withLock { $0 = true }
        return Self.gif
    }
}
