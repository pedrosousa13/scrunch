import Foundation
import ScrunchDecoderProtocol
@testable import ScrunchDecoderService
import Testing

/// Cancel stops a video shrink promptly (#133): the helper's encode ends at its next frame, not
/// when the video is done. Asserts on elapsed time, so it runs in the Timing step only.
@Suite(.hardwareEncoder) struct VideoCancelTimingTests {
    /// After `cancelOptimize`, the helper's shrink of a two-minute video returns within 1 s, so no
    /// encode keeps running after the run ends, and nothing is written.
    @Test func afterCancelTheShrinkOfALongVideoStopsWithinASecond() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "VideoCancelTimingTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "long.mov")
        // Small in pixels, long in frames: 2 minutes at 30 fps.
        try await VideoFixture.write(
            to: input, VideoFixture.Options(width: 640, height: 360, frames: 3_600, bitRate: 2_000_000)
        )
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

        // When the helper's shrink returns: its encode is over, not only its reply sent.
        async let ended: ContinuousClock.Instant = withCheckedContinuation { done in
            DispatchQueue.global().async {
                service.shrinkVideo(request) { _, _ in }
                done.resume(returning: ContinuousClock.now)
            }
        }
        // The encode is under way.
        try await Task.sleep(for: .seconds(1))
        let cancelled = ContinuousClock.now
        await withCheckedContinuation { done in service.cancelOptimize(id: request.id) { done.resume() } }
        let end = await ended

        #expect(end > cancelled, "the shrink ended before Cancel: the video is too short")
        #expect(end - cancelled < .seconds(1))
        #expect(try Data(contentsOf: output).isEmpty)
    }
}
