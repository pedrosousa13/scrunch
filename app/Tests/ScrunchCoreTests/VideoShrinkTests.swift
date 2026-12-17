import AVFoundation
import Foundation
import ScrunchDecoderProtocol
@testable import ScrunchDecoderService
import class ScrunchEngine.Cancellation
import Testing

/// The helper's video shrink (#125): AVFoundation reads the video from one file handle and
/// writes the result to another; HEVC first, H.264 when HEVC is not smaller, and the original
/// stays when neither is. At Lossless the samples are copied as they are.
@Suite(.hardwareEncoder) struct VideoShrinkTests {
    /// A folder for one test's files, deleted after it.
    private func withFolder(_ body: (URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "VideoShrinkTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(folder)
    }

    /// Shrinks `input` into a new file `out.<ext>` beside it, through file handles.
    private func shrink(
        _ input: URL, as type: ImageType, quality: QualityPreset, metadata: MetadataPolicy = MetadataPolicy(),
        table: VideoQuality = .calibrated
    ) async throws -> (VideoOutcome, URL) {
        let output = input.deletingLastPathComponent().appending(path: "out.\(input.pathExtension)")
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let reading = try FileHandle(forReadingFrom: input)
        let writing = try FileHandle(forWritingTo: output)
        defer {
            try? reading.close()
            try? writing.close()
        }
        let outcome = try await Video.shrink(
            input: reading, output: writing, type: type, quality: quality, metadata: metadata, table: table
        )
        return (outcome, output)
    }

    private func size(_ url: URL) throws -> Int {
        try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
    }

    /// A 1080p H.264 MOV at Balanced comes out as a smaller HEVC MOV with the same duration
    /// (within one frame), the same size in pixels and its audio, and its sampled frames meet
    /// the video Balanced target of 75. The clip is clean and at 100 Mb/s, as a screen or camera
    /// recording at a high bit rate.
    @Test func aBalancedH264MOVComesOutSmallerAsHEVC() async throws {
        try await withFolder { folder in
            let input = folder.appending(path: "clip.mov")
            var options = VideoFixture.Options(bitRate: 100_000_000)
            options.grain = 0
            try await VideoFixture.write(to: input, options)

            let (outcome, output) = try await shrink(input, as: .mov, quality: .balanced)

            guard case let .shrunk(result) = outcome else {
                Issue.record("expected a smaller video, got \(outcome)")
                return
            }
            #expect(result.codec == "hvc1")
            #expect(result.size == (try size(output)))
            #expect(result.size < (try size(input)))
            #expect(ImageType(signatureOf: try Data(contentsOf: output).prefix(64)) == .mov)
            let original = try await AVURLAsset(url: input).load(.duration).seconds
            #expect(abs(result.duration - original) <= 1.0 / 30)
            #expect(abs(try await AVURLAsset(url: output).load(.duration).seconds - original) <= 1.0 / 30)
            #expect(result.width == 1920)
            #expect(result.height == 1080)
            #expect(result.hasAudio)
            #expect((1...3).contains(result.scores.count))
            #expect(result.scores.allSatisfy { $0 >= 75 }, "scores \(result.scores)")
            let track = try #require(try await AVURLAsset(url: output).loadTracks(withMediaType: .video).first)
            let format = try #require(try await track.load(.formatDescriptions).first)
            #expect(CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC)
        }
    }

    /// A typical recording, a grainy 1080p H.264 at 30 Mb/s, shrinks at Balanced: it comes out
    /// as a smaller HEVC with the same duration and size in pixels, and its sampled frames meet
    /// the video Balanced target of 75 (docs/benchmarks/2026-12-10-video-quality.md).
    @Test func aTypical30MbpsH264ShrinksAtBalanced() async throws {
        try await withFolder { folder in
            let input = folder.appending(path: "clip.mov")
            try await VideoFixture.write(to: input, VideoFixture.Options(bitRate: 30_000_000))

            let (outcome, output) = try await shrink(input, as: .mov, quality: .balanced)

            guard case let .shrunk(result) = outcome else {
                Issue.record("expected a smaller video, got \(outcome)")
                return
            }
            #expect(result.codec == "hvc1")
            #expect(result.size < (try size(input)))
            let original = try await AVURLAsset(url: input).load(.duration).seconds
            #expect(abs(try await AVURLAsset(url: output).load(.duration).seconds - original) <= 1.0 / 30)
            #expect(result.width == 1920)
            #expect(result.height == 1080)
            #expect((1...3).contains(result.scores.count))
            #expect(result.scores.allSatisfy { $0 >= 75 }, "scores \(result.scores)")
        }
    }

    /// When the HEVC and the H.264 results are both larger than the original, nothing is written
    /// and the original stays as it is.
    @Test func whenNeitherCodecIsSmallerTheOriginalStays() async throws {
        try await withFolder { folder in
            let input = folder.appending(path: "small.mov")
            try await VideoFixture.write(to: input, VideoFixture.Options(width: 640, height: 360, frames: 15, bitRate: 100_000))
            let original = try Data(contentsOf: input)
            // The highest quality each encoder has: far larger than a 100 kb/s original.
            let highest = VideoQuality(hevc: [.balanced: 1], h264: [.balanced: 1])

            let (outcome, output) = try await shrink(input, as: .mov, quality: .balanced, table: highest)

            // With the original's facts, for Convert to GIF's offer (#126): 15 frames at 30 fps.
            guard case let .unchanged(reason, facts) = outcome else {
                Issue.record("not unchanged: \(outcome)")
                return
            }
            #expect(reason == .alreadyOptimal)
            #expect(abs(facts.duration - 0.5) < 0.05)
            #expect(!facts.isHDR)
            #expect(try size(output) == 0)
            #expect(try Data(contentsOf: input) == original)
        }
    }

    /// The helper ends a shrink that `cancelOptimize` names (#133), as it ends a resize: the
    /// reply goes with the cancelled error, so the app reports a cancel, and nothing is written.
    @Test func cancelOptimizeEndsAShrinkInTheHelper() async throws {
        try await withFolder { folder in
            let input = folder.appending(path: "clip.mov")
            try await VideoFixture.write(to: input, VideoFixture.Options(frames: 30))
            let output = folder.appending(path: "out.mov")
            FileManager.default.createFile(atPath: output.path, contents: nil)
            let reading = try FileHandle(forReadingFrom: input)
            let writing = try FileHandle(forUpdating: output)
            defer {
                try? reading.close()
                try? writing.close()
            }
            let service = DecoderService()
            let request = VideoRequest(input: reading, output: writing, type: .mov, quality: .balanced, metadata: MetadataPolicy())

            async let reply: (VideoReply?, String?) = withCheckedContinuation { done in
                DispatchQueue.global().async {
                    service.shrinkVideo(request) { done.resume(returning: ($0, $1)) }
                }
            }
            await withCheckedContinuation { done in service.cancelOptimize(id: request.id) { done.resume() } }
            let (video, error) = await reply

            #expect(video == nil)
            #expect(error == DecoderHelper.cancelled)
            #expect(try Data(contentsOf: output).isEmpty)
        }
    }

    /// A request in the helper that `cancelOptimize` ends (#133).
    enum CancelledRequest: CaseIterable {
        case shrink, removeAudio
    }

    /// After `cancelOptimize`, the helper's temporary copies of a video shrink and of a Remove
    /// audio are gone from its work folder (#133), not only the output left empty.
    @Test(arguments: CancelledRequest.allCases)
    func aCancelledShrinkOrRemoveAudioLeavesNoCopyInTheWorkFolder(_ request: CancelledRequest) async throws {
        try await withFolder { folder in
            let input = folder.appending(path: "clip.mov")
            // 30 s, so the request is still at work when the cancel comes.
            try await VideoFixture.write(
                to: input, VideoFixture.Options(width: 640, height: 360, frames: 900, bitRate: 2_000_000)
            )
            let work = folder.appending(path: "Work", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
            let service = DecoderService(work: work)
            func inWork() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: work.path)) ?? [] }

            let output = folder.appending(path: "out.mov")
            FileManager.default.createFile(atPath: output.path, contents: nil)
            let reading = try FileHandle(forReadingFrom: input)
            let writing = try FileHandle(forUpdating: output)
            defer {
                try? reading.close()
                try? writing.close()
            }
            let id = UUID()
            async let error: String? = withCheckedContinuation { done in
                DispatchQueue.global().async {
                    switch request {
                    case .shrink:
                        service.shrinkVideo(VideoRequest(
                            input: reading, output: writing, type: .mov, quality: .balanced,
                            metadata: MetadataPolicy(), id: id
                        )) { done.resume(returning: $1) }
                    case .removeAudio:
                        service.removeAudio(AudioRemovalRequest(
                            input: reading, output: writing, type: .mov, metadata: MetadataPolicy(), id: id
                        )) { done.resume(returning: $1) }
                    }
                }
            }
            try await XPCEngineTests.eventually { !inWork().isEmpty }
            await withCheckedContinuation { done in service.cancelOptimize(id: id) { done.resume() } }

            #expect(await error == DecoderHelper.cancelled)
            // The encode stops at its next sample, then deletes its copies.
            try await XPCEngineTests.eventually { inWork().isEmpty }
            #expect(try Data(contentsOf: output).isEmpty)
        }
    }

    /// A Cancel before the first copy of the input stops the shrink there (#133): the input is
    /// never read as a video, and nothing is written. The input here is not a video, so a shrink
    /// that went on would fail as unreadable, not as cancelled.
    @Test func aCancelBeforeTheFirstCopyStopsTheShrinkAndWritesNothing() async throws {
        try await withFolder { folder in
            let input = folder.appending(path: "clip.mov")
            try Data(repeating: 7, count: 10_000_000).write(to: input)
            let output = folder.appending(path: "out.mov")
            FileManager.default.createFile(atPath: output.path, contents: nil)
            let reading = try FileHandle(forReadingFrom: input)
            let writing = try FileHandle(forWritingTo: output)
            defer {
                try? reading.close()
                try? writing.close()
            }
            let cancellation = Cancellation()
            cancellation.cancel()

            await #expect(throws: CancellationError.self) {
                try await Video.shrink(
                    input: reading, output: writing, type: .mov, quality: .balanced, metadata: MetadataPolicy(),
                    cancellation: cancellation
                )
            }
            #expect(try Data(contentsOf: output).isEmpty)
        }
    }

    /// A Cancel while a shrunk video's frames are scored stops the scoring at the next sample
    /// (#133), not after the last one.
    @Test func aCancelStopsTheFrameScoresAtTheNextSample() async throws {
        try await withFolder { folder in
            let input = folder.appending(path: "clip.mov")
            try await VideoFixture.write(to: input, VideoFixture.Options(frames: 30))
            let asset = AVURLAsset(url: input)
            let cancellation = Cancellation()
            cancellation.cancel()

            await #expect(throws: CancellationError.self) {
                try await VideoFrameScore.scores(of: asset, against: asset, target: 75, cancellation: cancellation)
            }
        }
    }

    /// At Lossless the video is only written again in its container: the same video and audio
    /// samples, byte for byte, with the metadata the policy removes gone.
    @Test func losslessCopiesTheVideoAndAudioSamples() async throws {
        try await withFolder { folder in
            let input = folder.appending(path: "clip.mov")
            var options = VideoFixture.Options(width: 640, height: 360, frames: 15)
            options.metadata = VideoFixture.locationAndTitle()
            try await VideoFixture.write(to: input, options)

            let (outcome, output) = try await shrink(input, as: .mov, quality: .lossless)

            guard case let .shrunk(result) = outcome else {
                Issue.record("expected a smaller video, got \(outcome)")
                return
            }
            #expect(result.codec == "avc1")
            #expect(result.scores.isEmpty)
            #expect(result.hasAudio)
            #expect(try await VideoFixture.sampleData(of: output, .video) == VideoFixture.sampleData(of: input, .video))
            #expect(try await VideoFixture.sampleData(of: output, .audio) == VideoFixture.sampleData(of: input, .audio))
        }
    }

    /// With Remove location on, the QuickTime location atoms go, in the metadata and in the user
    /// data; with Keep other metadata on, the title stays.
    @Test(arguments: [QualityPreset.lossless, .smallest])
    func removeLocationRemovesTheQuickTimeLocation(_ quality: QualityPreset) async throws {
        try await withFolder { folder in
            let input = folder.appending(path: "located.mov")
            var options = VideoFixture.Options(width: 640, height: 360, frames: 15, bitRate: 8_000_000)
            options.metadata = VideoFixture.locationAndTitle()
            try await VideoFixture.write(to: input, options)
            #expect(try Data(contentsOf: input).contains(Data(VideoFixture.location.utf8)))

            let (outcome, output) = try await shrink(
                input, as: .mov, quality: quality, metadata: MetadataPolicy(removeLocation: true, keepOther: true)
            )

            guard case .shrunk = outcome else {
                Issue.record("expected a smaller video, got \(outcome)")
                return
            }
            let bytes = try Data(contentsOf: output)
            #expect(!bytes.contains(Data(VideoFixture.location.utf8)))
            #expect(!bytes.contains(Data("ISO6709".utf8)))
            #expect(!bytes.contains(Data([0xA9]) + Data("xyz".utf8)))
            #expect(bytes.contains(Data("Scrunch fixture title".utf8)))
            let metadata = try await AVURLAsset(url: output).load(.metadata)
            #expect(!metadata.contains { $0.identifier?.rawValue.lowercased().contains("location") == true })
        }
    }

    /// A metadata item with `identifier` and a text value.
    private func item(_ identifier: AVMetadataIdentifier) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = identifier
        item.value = "+48.8577+002.2950/" as NSString
        return item
    }

    /// The location keys are the QuickTime metadata keys under "com.apple.quicktime.location.",
    /// the user data "©xyz" (ISO 6709), the 3GPP location and the common location key.
    @Test(arguments: [
        AVMetadataIdentifier.commonIdentifierLocation, .quickTimeMetadataLocationISO6709, .quickTimeMetadataLocationName,
        .quickTimeMetadataLocationBody, .quickTimeMetadataLocationNote, .quickTimeMetadataLocationRole,
        .quickTimeMetadataLocationDate, .quickTimeMetadataLocationHorizontalAccuracyInMeters,
        .quickTimeUserDataLocationISO6709, .identifier3GPUserDataLocation,
        AVMetadataItem.identifier(forKey: "com.apple.quicktime.location.motion", keySpace: .quickTimeMetadata)!,
    ])
    func aLocationKeyIsALocation(_ identifier: AVMetadataIdentifier) {
        #expect(Video.isLocation(item(identifier)))
    }

    /// A key that only has "xyz" or "location" in its name is not a location.
    @Test(arguments: [
        AVMetadataItem.identifier(forKey: "com.example.xyzzy", keySpace: .quickTimeMetadata)!,
        AVMetadataItem.identifier(forKey: "com.example.relocation", keySpace: .quickTimeMetadata)!,
        AVMetadataIdentifier.quickTimeMetadataTitle,
    ])
    func aKeyThatOnlyContainsXYZOrLocationIsNotALocation(_ identifier: AVMetadataIdentifier) {
        #expect(!Video.isLocation(item(identifier)))
    }
}
