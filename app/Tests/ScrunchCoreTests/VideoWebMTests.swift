import Foundation
import ScrunchDecoderProtocol
@testable import ScrunchDecoderService
import ScrunchEngine
import Synchronization
import Testing

/// The helper's half of Convert to WebM (#130): AVFoundation decodes the video from one file
/// handle, every frame upright and its sound at 48 kHz, and hands them to the engine's WebM
/// encoder (AV1 and Opus); the WebM goes to the other handle. AVFoundation cannot read a WebM,
/// so the engine's `readWebm` says what it holds.
@Suite struct VideoWebMTests {
    /// A folder for one test's files, deleted after it.
    private func withFolder(_ body: (URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "VideoWebMTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(folder)
    }

    /// A 1 s, 30 fps, 320 x 180 MOV, with a 44.1 kHz AAC tone when `audio`.
    private func clip(in folder: URL, audio: Bool) async throws -> URL {
        let input = folder.appending(path: "clip.mov")
        var options = VideoFixture.Options(width: 320, height: 180, frames: 30, bitRate: 1_000_000)
        options.audio = audio
        options.grain = 0
        try await VideoFixture.write(to: input, options)
        return input
    }

    /// Converts `input` into a new file `out.webm` beside it, through file handles.
    private func convert(
        _ input: URL, cancellation: Cancellation = Cancellation(), encoder: VideoWebM.MakeEncoder? = nil
    ) async throws -> (size: Int, output: URL) {
        let output = input.deletingLastPathComponent().appending(path: "out.webm")
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let reading = try FileHandle(forReadingFrom: input)
        let writing = try FileHandle(forWritingTo: output)
        defer {
            try? reading.close()
            try? writing.close()
        }
        let size = if let encoder {
            try await VideoWebM.convert(
                input: reading, output: writing, type: .mov, quality: .balanced, cancellation: cancellation, encoder: encoder
            )
        } else {
            try await VideoWebM.convert(
                input: reading, output: writing, type: .mov, quality: .balanced, cancellation: cancellation
            )
        }
        return (size, output)
    }

    /// With the engine's encoder, a 1 s video with AAC sound gives a WebM of AV1 and Opus, of the
    /// same size, with every frame, as long within one frame.
    @Test func aVideoWithSoundGivesAWebMOfAV1AndOpus() async throws {
        try await withFolder { folder in
            let input = try await clip(in: folder, audio: true)

            let (size, output) = try await convert(input)

            let data = try Data(contentsOf: output)
            #expect(size == data.count)
            let webm = try readWebm(webm: data)
            #expect(webm.videoCodec == "V_AV1")
            #expect(webm.audioCodec == "A_OPUS")
            #expect(webm.audioChannels == 1)
            #expect(webm.width == 320)
            #expect(webm.height == 180)
            #expect(webm.videoFrames == 30)
            #expect(abs(webm.duration - 1) <= 1.0 / 30)
        }
    }

    /// A video with no sound gives a WebM with no audio track.
    @Test func aVideoWithNoSoundGivesAWebMWithNoAudioTrack() async throws {
        try await withFolder { folder in
            let input = try await clip(in: folder, audio: false)

            let (_, output) = try await convert(input)

            let webm = try readWebm(webm: try Data(contentsOf: output))
            #expect(webm.videoCodec == "V_AV1")
            #expect(webm.audioCodec == nil)
            #expect(webm.audioChannels == 0)
            #expect(abs(webm.duration - 1) <= 1.0 / 30)
        }
    }

    /// The helper makes the encoder for the video's upright size, frame rate, channels and the
    /// run's preset, and hands it each frame in order with its time, and the sound at 48 kHz.
    @Test func theHelperHandsTheEncoderEveryFrameAndTheSound() async throws {
        try await withFolder { folder in
            let input = try await clip(in: folder, audio: true)
            let encoder = FakeWebMEncoder()

            let (size, output) = try await convert(input) { width, height, rate, channels, quality, _ in
                encoder.start(width: width, height: height, frameRate: rate, channels: channels, quality: quality)
                return encoder
            }

            let made = encoder.made
            #expect(made.width == 320)
            #expect(made.height == 180)
            #expect(abs(made.frameRate - 30) < 0.01)
            #expect(made.channels == 1)
            #expect(made.quality == .balanced)
            #expect(made.timestamps.count == 30)
            #expect(made.frameSizes.allSatisfy { $0 == 320 * 180 * 4 })
            for (index, timestamp) in made.timestamps.enumerated() {
                #expect(abs(timestamp - Double(index) / 30) < 1e-3)
            }
            // About 1 s at 48 kHz: AAC's priming and the resampler may add or drop a little.
            #expect(abs(made.samples - 48_000) <= 2_400)
            #expect(try Data(contentsOf: output) == FakeWebMEncoder.webm)
            #expect(size == FakeWebMEncoder.webm.count)
        }
    }

    /// Cancel (`cancelOptimize` with the request's id) stops the helper's work at the next
    /// frame: no more frames are decoded, the WebM is never finished, and nothing is written.
    @Test func cancelStopsAtTheNextFrameAndWritesNothing() async throws {
        try await withFolder { folder in
            let input = try await clip(in: folder, audio: false)
            let cancellation = Cancellation()
            let encoder = FakeWebMEncoder(onFrame: { cancellation.cancel() })

            await #expect(throws: (any Error).self) {
                try await convert(input, cancellation: cancellation) { _, _, _, _, _, _ in encoder }
            }

            #expect(encoder.made.timestamps.count == 1)
            #expect(!encoder.finished)
            #expect(try Data(contentsOf: folder.appending(path: "out.webm")).isEmpty)
        }
    }

    /// A file that is not a video AVFoundation reads is an error, and nothing is written.
    @Test func aFileThatIsNotAVideoIsAnErrorAndWritesNothing() async throws {
        try await withFolder { folder in
            let input = folder.appending(path: "clip.mov")
            try Data(repeating: 1, count: 4_000).write(to: input)

            await #expect(throws: (any Error).self) { try await convert(input) }

            #expect(try Data(contentsOf: folder.appending(path: "out.webm")).isEmpty)
        }
    }
}

/// Records what the helper hands it, and gives `webm` back.
final class FakeWebMEncoder: VideoWebM.Encoder, @unchecked Sendable {
    struct Made {
        var width = 0
        var height = 0
        var frameRate = 0.0
        var channels: Int?
        var quality: QualityPreset?
        var frameSizes: [Int] = []
        var timestamps: [Double] = []
        /// Sample frames, per channel.
        var samples = 0
    }

    static let webm = Data([0x1A, 0x45, 0xDF, 0xA3]) + Data(repeating: 2, count: 300)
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

    func start(width: Int, height: Int, frameRate: Double, channels: Int?, quality: QualityPreset) {
        state.withLock {
            $0.width = width
            $0.height = height
            $0.frameRate = frameRate
            $0.channels = channels
            $0.quality = quality
        }
    }

    func addFrame(rgba: Data, timestamp: Double) throws {
        state.withLock {
            $0.frameSizes.append(rgba.count)
            $0.timestamps.append(timestamp)
        }
        onFrame()
    }

    func addAudio(samples: [Float]) throws {
        state.withLock { $0.samples += samples.count / max($0.channels ?? 1, 1) }
    }

    func finish() throws -> Data {
        isFinished.withLock { $0 = true }
        return Self.webm
    }
}
