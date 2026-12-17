import AVFoundation
import Foundation
import ScrunchDecoderProtocol
@testable import ScrunchDecoderService
import class ScrunchEngine.Cancellation
import Testing

/// Remove audio (#127) in the decoder helper: the helper reports whether a video has audio, for
/// every video it shrinks or leaves as it is, and writes a video again without its audio tracks,
/// the video track's samples copied as they are.
@Suite(.hardwareEncoder) struct VideoAudioRemovalTests {
    /// A folder for one test's files, deleted after it.
    private func withFolder(_ body: (URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "VideoAudioRemovalTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(folder)
    }

    /// An empty file beside `input`, named `name`, and handles to read `input` and write it.
    private func handles(_ input: URL, output name: String) throws -> (FileHandle, FileHandle, URL) {
        let output = input.deletingLastPathComponent().appending(path: name)
        FileManager.default.createFile(atPath: output.path, contents: nil)
        return (try FileHandle(forReadingFrom: input), try FileHandle(forUpdating: output), output)
    }

    /// The facts of a video the helper leaves as it is, at the highest quality each encoder has,
    /// which is far larger than a 100 kb/s original.
    private func factsLeftAsItIs(_ input: URL) async throws -> VideoFacts {
        let (reading, writing, _) = try handles(input, output: "out.mov")
        defer {
            try? reading.close()
            try? writing.close()
        }
        let outcome = try await Video.shrink(
            input: reading, output: writing, type: .mov, quality: .balanced, metadata: MetadataPolicy(),
            table: VideoQuality(hevc: [.balanced: 1], h264: [.balanced: 1])
        )
        guard case let .unchanged(_, facts) = outcome else {
            Issue.record("not unchanged: \(outcome)")
            return outcome.facts
        }
        return facts
    }

    /// Already optimal still says whether the video has audio, so its capsule can offer Remove
    /// audio: true with an AAC track, false with none.
    @Test(arguments: [true, false])
    func aVideoLeftAsItIsSaysWhetherItHasAudio(_ audio: Bool) async throws {
        try await withFolder { folder in
            let input = folder.appending(path: "small.mov")
            var options = VideoFixture.Options(width: 640, height: 360, frames: 15, bitRate: 100_000)
            options.audio = audio
            try await VideoFixture.write(to: input, options)

            #expect(try await factsLeftAsItIs(input).hasAudio == audio)
        }
    }

    /// A shrunk video's facts say whether it has audio too.
    @Test(arguments: [true, false])
    func aShrunkVideoSaysWhetherItHasAudio(_ audio: Bool) async throws {
        try await withFolder { folder in
            let input = folder.appending(path: "clip.mov")
            var options = VideoFixture.Options(width: 640, height: 360, frames: 15)
            options.audio = audio
            // Metadata that the policy drops, so a Lossless copy comes out smaller.
            options.metadata = VideoFixture.locationAndTitle()
            try await VideoFixture.write(to: input, options)
            let (reading, writing, _) = try handles(input, output: "out.mov")
            defer {
                try? reading.close()
                try? writing.close()
            }

            let outcome = try await Video.shrink(
                input: reading, output: writing, type: .mov, quality: .lossless, metadata: MetadataPolicy()
            )

            guard case .shrunk = outcome else {
                Issue.record("expected a smaller video, got \(outcome)")
                return
            }
            #expect(outcome.facts.hasAudio == audio)
        }
    }

    /// The helper's reply carries a video left as it is's audio flag over XPC.
    @Test func theReplyOfAVideoLeftAsItIsKeepsItsAudioFlag() throws {
        let reply = VideoReply(.unchanged(.alreadyOptimal, VideoFacts(duration: 2, isHDR: false, hasAudio: true)))
        let data = try NSKeyedArchiver.archivedData(withRootObject: reply, requiringSecureCoding: true)

        let decoded = try #require(try NSKeyedUnarchiver.unarchivedObject(ofClass: VideoReply.self, from: data))

        #expect(decoded.outcome == reply.outcome)
    }

    /// A MOV with AAC audio comes out with no audio track, and its video track as it was: the
    /// same samples, byte for byte, so the same frame count and duration.
    @Test func aVideoWithAACAudioComesOutWithNoAudioAndTheSameVideoTrack() async throws {
        try await withFolder { folder in
            let input = folder.appending(path: "clip.mov")
            try await VideoFixture.write(to: input, VideoFixture.Options(width: 640, height: 360, frames: 15))
            #expect(try await AVURLAsset(url: input).loadTracks(withMediaType: .audio).count == 1)
            let (reading, writing, output) = try handles(input, output: "silent.mov")
            defer {
                try? reading.close()
                try? writing.close()
            }

            let size = try await Video.removeAudio(input: reading, output: writing, type: .mov, metadata: MetadataPolicy())

            #expect(size == (try FileManager.default.attributesOfItem(atPath: output.path)[.size] as? Int))
            #expect(ImageType(signatureOf: try Data(contentsOf: output).prefix(64)) == .mov)
            let result = AVURLAsset(url: output)
            #expect(try await result.loadTracks(withMediaType: .audio).isEmpty)
            #expect(try await VideoFixture.sampleData(of: output, .video) == VideoFixture.sampleData(of: input, .video))
            #expect(try await frameCount(output) == 15)
            #expect(try await frameCount(output) == frameCount(input))
            #expect(try await videoDuration(output) == videoDuration(input))
        }
    }

    /// The helper ends a Remove audio that `cancelOptimize` names (#133), as it ends a video
    /// shrink: the reply goes with the cancelled error, and nothing is written.
    @Test func cancelOptimizeEndsARemoveAudioInTheHelper() async throws {
        try await withFolder { folder in
            let input = folder.appending(path: "clip.mov")
            try await VideoFixture.write(to: input, VideoFixture.Options(frames: 30))
            let (reading, writing, output) = try handles(input, output: "silent.mov")
            defer {
                try? reading.close()
                try? writing.close()
            }
            let service = DecoderService()
            let request = AudioRemovalRequest(input: reading, output: writing, type: .mov, metadata: MetadataPolicy())

            async let reply: (Int, String?) = withCheckedContinuation { done in
                DispatchQueue.global().async {
                    service.removeAudio(request) { done.resume(returning: ($0, $1)) }
                }
            }
            await withCheckedContinuation { done in service.cancelOptimize(id: request.id) { done.resume() } }
            let (size, error) = await reply

            #expect(size == 0)
            #expect(error == DecoderHelper.cancelled)
            #expect(try Data(contentsOf: output).isEmpty)
        }
    }

    /// A Cancel before the first copy of the input stops a Remove audio there (#133), as it stops
    /// a shrink: the input is never read as a video, and nothing is written. The input here is not
    /// a video, so a Remove audio that went on would fail as unreadable, not as cancelled.
    @Test func aCancelBeforeTheFirstCopyStopsARemoveAudioAndWritesNothing() async throws {
        try await withFolder { folder in
            let input = folder.appending(path: "clip.mov")
            try Data(repeating: 7, count: 10_000_000).write(to: input)
            let (reading, writing, output) = try handles(input, output: "silent.mov")
            defer {
                try? reading.close()
                try? writing.close()
            }
            let cancellation = Cancellation()
            cancellation.cancel()

            await #expect(throws: CancellationError.self) {
                try await Video.removeAudio(
                    input: reading, output: writing, type: .mov, metadata: MetadataPolicy(), cancellation: cancellation
                )
            }
            #expect(try Data(contentsOf: output).isEmpty)
        }
    }

    /// The request carries its id over XPC, for `cancelOptimize` (#133).
    @Test func theRequestCarriesItsID() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "VideoAudioRemovalTests-\(UUID().uuidString)")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let request = AudioRemovalRequest(input: handle, output: handle, type: .mov, metadata: MetadataPolicy())

        let coder = KeepingCoder()
        request.encode(with: coder)

        #expect(AudioRemovalRequest(coder: coder)?.id == request.id)
    }

    /// The new file keeps the metadata the policy keeps: with Remove location on, the location
    /// goes; with Keep other metadata on, the title stays.
    @Test func theMetadataPolicyAppliesToTheNewFile() async throws {
        try await withFolder { folder in
            let input = folder.appending(path: "located.mov")
            var options = VideoFixture.Options(width: 640, height: 360, frames: 15)
            options.metadata = VideoFixture.locationAndTitle()
            try await VideoFixture.write(to: input, options)
            let (reading, writing, output) = try handles(input, output: "silent.mov")
            defer {
                try? reading.close()
                try? writing.close()
            }

            _ = try await Video.removeAudio(
                input: reading, output: writing, type: .mov, metadata: MetadataPolicy(removeLocation: true, keepOther: true)
            )

            let bytes = try Data(contentsOf: output)
            #expect(!bytes.contains(Data(VideoFixture.location.utf8)))
            #expect(bytes.contains(Data("Scrunch fixture title".utf8)))
            #expect(try await AVURLAsset(url: output).loadTracks(withMediaType: .audio).isEmpty)
        }
    }

    /// How many samples the video track holds.
    private func frameCount(_ url: URL) async throws -> Int {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        reader.startReading()
        var count = 0
        while let buffer = output.copyNextSampleBuffer() { count += CMSampleBufferGetNumSamples(buffer) }
        return count
    }

    /// How long the video track plays.
    private func videoDuration(_ url: URL) async throws -> CMTime {
        let track = try #require(try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first)
        return try await track.load(.timeRange).duration
    }
}
