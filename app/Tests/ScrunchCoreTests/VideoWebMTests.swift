import Foundation
import ScrunchDecoderProtocol
@testable import ScrunchDecoderService
import ScrunchEngine
import Synchronization
import Testing

/// The helper's half of Convert to WebM (#130): AVFoundation decodes the video from one file
/// handle, every frame upright and its sound at 48 kHz, and hands them to the engine's WebM
/// encoder (AV1 and Opus), which writes the WebM into the other handle. AVFoundation cannot read
/// a WebM, so the engine's `readWebm` says what it holds.
@Suite(.hardwareEncoder) struct VideoWebMTests {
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

    /// The engine's encoder at rav1e's fastest speed, so a test finishes quickly; the app uses
    /// a slower one.
    private static let fastEncoder: VideoWebM.MakeEncoder = { output, width, height, rate, channels, quality, cancel in
        try WebmEncoder.withSpeed(
            output: output.fileDescriptor, width: UInt32(width), height: UInt32(height), frameRate: rate,
            audioChannels: channels.map(UInt8.init), quality: quality.engineQuality, cancellation: cancel,
            speed: 10
        )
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

    /// The acceptance check: a 5 s 1080p video with AAC sound gives a WebM of AV1 and Opus, as
    /// long within one frame and as large. At 10 fps, and rav1e's fastest speed, to keep it light.
    @Test func fiveSecondsOf1080pWithAACGiveAWebMOfAV1AndOpusAsLongAndAsLarge() async throws {
        try await withFolder { folder in
            let input = folder.appending(path: "clip.mov")
            var options = VideoFixture.Options(width: 1920, height: 1080, frames: 50, bitRate: 4_000_000)
            options.framesPerSecond = 10
            options.grain = 0
            try await VideoFixture.write(to: input, options)

            let (size, output) = try await convert(input, encoder: Self.fastEncoder)

            let data = try Data(contentsOf: output)
            #expect(size == data.count)
            let webm = try readWebm(webm: data)
            #expect(webm.videoCodec == "V_AV1")
            #expect(webm.audioCodec == "A_OPUS")
            #expect(webm.audioSampleRate == 48_000)
            #expect(webm.width == 1920)
            #expect(webm.height == 1080)
            #expect(webm.videoFrames == 50)
            #expect(abs(webm.duration - 5) <= 1.0 / 10, "\(webm.duration) s")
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

            let (size, output) = try await convert(input) { output, width, height, rate, channels, quality, _ in
                encoder.start(
                    output: output, width: width, height: height, frameRate: rate, channels: channels, quality: quality
                )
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

    /// What the encoder wrote before a failure is removed: the output is left empty.
    @Test func aFailureLeavesTheOutputEmpty() async throws {
        try await withFolder { folder in
            let input = try await clip(in: folder, audio: false)
            let encoder = FakeWebMEncoder(failsOnFrame: 3)

            await #expect(throws: (any Error).self) {
                try await convert(input) { output, width, height, rate, channels, quality, _ in
                    encoder.start(
                        output: output, width: width, height: height, frameRate: rate, channels: channels,
                        quality: quality
                    )
                    return encoder
                }
            }

            #expect(try Data(contentsOf: folder.appending(path: "out.webm")).isEmpty)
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
                try await convert(input, cancellation: cancellation) { _, _, _, _, _, _, _ in encoder }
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

/// Records what the helper hands it, and writes `webm` into the output: part of it with each
/// frame, as the engine's encoder writes as it goes, the rest when finished.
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
    private let output = Mutex<FileHandle?>(nil)
    private let onFrame: @Sendable () -> Void
    private let failsOnFrame: Int?

    /// `onFrame` runs after each frame is taken; with `failsOnFrame`, that frame (from 1) fails.
    init(onFrame: @escaping @Sendable () -> Void = {}, failsOnFrame: Int? = nil) {
        self.onFrame = onFrame
        self.failsOnFrame = failsOnFrame
    }

    var made: Made { state.withLock { $0 } }
    /// `finish` was called.
    var finished: Bool { isFinished.withLock { $0 } }

    func start(output: FileHandle, width: Int, height: Int, frameRate: Double, channels: Int?, quality: QualityPreset) {
        self.output.withLock { $0 = output }
        state.withLock {
            $0.width = width
            $0.height = height
            $0.frameRate = frameRate
            $0.channels = channels
            $0.quality = quality
        }
    }

    func addFrame(rgba: Data, timestamp: Double) throws {
        let count = state.withLock {
            $0.frameSizes.append(rgba.count)
            $0.timestamps.append(timestamp)
            return $0.timestamps.count
        }
        if count == failsOnFrame { throw CocoaError(.fileWriteUnknown) }
        // A byte of the WebM a frame, as the engine writes as it goes.
        if count <= 4 { try output.withLock { try $0?.write(contentsOf: Self.webm[count - 1 ..< count]) } }
        onFrame()
    }

    func addAudio(samples: [Float]) throws {
        state.withLock { $0.samples += samples.count / max($0.channels ?? 1, 1) }
    }

    func finish() throws -> UInt64 {
        isFinished.withLock { $0 = true }
        let written = min(state.withLock { $0.timestamps.count }, 4)
        try output.withLock { try $0?.write(contentsOf: Self.webm[written...]) }
        return UInt64(Self.webm.count)
    }
}
