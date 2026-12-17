import AVFoundation
import Foundation
import ScrunchDecoderProtocol
@testable import ScrunchDecoderService
import class ScrunchEngine.Cancellation
import enum ScrunchEngine.EngineError
import Testing

/// The helper's video encode with an output size and a crop (#129): the minus button and Crop
/// of a video result. The video is encoded again at the size, cropped to the rectangle, as the
/// picture shows; the duration and the audio stay.
@Suite(.hardwareEncoder) struct VideoResizeTests {
    /// A folder for one test's files, deleted after it.
    private func withFolder(_ body: (URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "VideoResizeTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(folder)
    }

    /// Encodes `input` again at `size`, cropped to `crop`, into `out.mov` beside it.
    private func resize(
        _ input: URL, to size: PixelSize, crop: PixelRect? = nil, quality: QualityPreset = .balanced
    ) async throws -> (VideoResult, URL) {
        let output = input.deletingLastPathComponent().appending(path: "out.mov")
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let reading = try FileHandle(forReadingFrom: input)
        let writing = try FileHandle(forUpdating: output)
        defer {
            try? reading.close()
            try? writing.close()
        }
        let result = try await Video.resize(
            input: reading, output: writing, type: .mov, quality: quality, metadata: MetadataPolicy(), size: size, crop: crop
        )
        return (result, output)
    }

    /// The size the video track shows at, after its preferred transform.
    private func shownSize(_ url: URL) async throws -> PixelSize {
        let track = try #require(try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first)
        let (natural, transform) = try await track.load(.naturalSize, .preferredTransform)
        let shown = CGRect(origin: .zero, size: natural).applying(transform).size
        return PixelSize(width: Int(abs(shown.width).rounded()), height: Int(abs(shown.height).rounded()))
    }

    private func duration(_ url: URL) async throws -> Double {
        try await AVURLAsset(url: url).load(.duration).seconds
    }

    private func hasAudio(_ url: URL) async throws -> Bool {
        !(try await AVURLAsset(url: url).loadTracks(withMediaType: .audio).isEmpty)
    }

    /// One press of the minus button on 1920 × 1080: 1440 × 810, the same duration, the audio.
    @Test func a1920By1080VideoAt1440By810KeepsItsDurationAndAudio() async throws {
        try await withFolder { folder in
            let input = folder.appending(path: "clip.mov")
            try await VideoFixture.write(to: input, VideoFixture.Options(frames: 3))

            let (result, output) = try await resize(input, to: PixelSize(width: 1440, height: 810))

            #expect(try await shownSize(output) == PixelSize(width: 1440, height: 810))
            #expect(result.width == 1440)
            #expect(result.height == 810)
            #expect(abs(try await duration(output) - (try await duration(input))) <= 1.0 / 30)
            #expect(try await hasAudio(output))
            #expect(result.hasAudio)
            #expect(result.size == (try Data(contentsOf: output)).count)
        }
    }

    /// A 1:1 crop of 1920 × 1080: the centred 1080 × 1080, the same duration, the audio.
    @Test func aSquareCropOf1920By1080Is1080By1080WithItsDurationAndAudio() async throws {
        try await withFolder { folder in
            let input = folder.appending(path: "clip.mov")
            try await VideoFixture.write(to: input, VideoFixture.Options(frames: 3))

            let (_, output) = try await resize(
                input, to: PixelSize(width: 1080, height: 1080), crop: PixelRect(x: 420, y: 0, width: 1080, height: 1080)
            )

            #expect(try await shownSize(output) == PixelSize(width: 1080, height: 1080))
            #expect(abs(try await duration(output) - (try await duration(input))) <= 1.0 / 30)
            #expect(try await hasAudio(output))
            // The picture is the centre of the original's, not all of it squeezed.
            let original = try await firstFrame(input)
            let centre = try #require(original.cropping(to: CGRect(x: 420, y: 0, width: 1080, height: 1080)))
            let cropped = try await firstFrame(output)
            #expect(difference(cropped, centre) < difference(cropped, original) / 2)
        }
    }

    /// The first frame, as it shows.
    private func firstFrame(_ url: URL) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try await generator.image(at: .zero).image
    }

    /// The mean difference of two pictures' gray levels, each drawn at 16 × 16.
    private func difference(_ a: CGImage, _ b: CGImage) -> Double {
        func gray(_ image: CGImage) -> [UInt8] {
            var pixels = [UInt8](repeating: 0, count: 16 * 16)
            pixels.withUnsafeMutableBytes { bytes in
                let context = CGContext(
                    data: bytes.baseAddress, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 16,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0
                )
                context?.interpolationQuality = .medium
                context?.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
            }
            return pixels
        }
        return zip(gray(a), gray(b)).map { abs(Double($0) - Double($1)) }.reduce(0, +) / 256
    }

    /// A video recorded upright, 640 × 360 stored with a quarter turn, shows at 360 × 640: the
    /// size and the crop are as it shows, and the result still shows upright.
    @Test func anUprightVideoIsCroppedAndSizedAsItShows() async throws {
        try await withFolder { folder in
            let input = folder.appending(path: "clip.mov")
            var options = VideoFixture.Options(width: 640, height: 360, frames: 3, audio: false)
            options.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 360, ty: 0)
            try await VideoFixture.write(to: input, options)

            let (result, output) = try await resize(
                input, to: PixelSize(width: 270, height: 270), crop: PixelRect(x: 0, y: 140, width: 360, height: 360)
            )

            #expect(try await shownSize(output) == PixelSize(width: 270, height: 270))
            #expect(result.width == 270)

            let (scaled, again) = try await resize(input, to: PixelSize(width: 270, height: 480))
            #expect(try await shownSize(again) == PixelSize(width: 270, height: 480))
            #expect((scaled.width, scaled.height) == (270, 480))
        }
    }

    /// The helper says how large a video it left as it is shows, for the capsule's minus button.
    @Test func aVideoLeftAsItIsSaysItsShownSize() async throws {
        try await withFolder { folder in
            let input = folder.appending(path: "clip.mov")
            var options = VideoFixture.Options(width: 640, height: 360, frames: 3, bitRate: 100_000, audio: false)
            options.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 360, ty: 0)
            try await VideoFixture.write(to: input, options)
            let output = folder.appending(path: "out.mov")
            FileManager.default.createFile(atPath: output.path, contents: nil)
            let reading = try FileHandle(forReadingFrom: input)
            let writing = try FileHandle(forUpdating: output)
            defer {
                try? reading.close()
                try? writing.close()
            }

            let outcome = try await Video.shrink(
                input: reading, output: writing, type: .mov, quality: .balanced, metadata: MetadataPolicy(),
                table: VideoQuality(hevc: [.balanced: 1], h264: [.balanced: 1])
            )

            #expect(outcome.facts.width == 360)
            #expect(outcome.facts.height == 640)
        }
    }

    /// Cancel (`cancelOptimize` with the request's id) stops the helper's encode at the next
    /// frame: it throws, and nothing is written.
    @Test func aCancelledResizeStopsAtTheNextFrameAndWritesNothing() async throws {
        try await withFolder { folder in
            let input = folder.appending(path: "clip.mov")
            try await VideoFixture.write(to: input, VideoFixture.Options(width: 640, height: 360, frames: 3))
            let output = folder.appending(path: "out.mov")
            FileManager.default.createFile(atPath: output.path, contents: nil)
            let reading = try FileHandle(forReadingFrom: input)
            let writing = try FileHandle(forUpdating: output)
            defer {
                try? reading.close()
                try? writing.close()
            }
            let cancellation = Cancellation()
            cancellation.cancel()

            await #expect(throws: CancellationError.self) {
                try await Video.resize(
                    input: reading, output: writing, type: .mov, quality: .balanced, metadata: MetadataPolicy(),
                    size: PixelSize(width: 320, height: 180), crop: nil, cancellation: cancellation
                )
            }

            #expect(try Data(contentsOf: output).isEmpty)
        }
    }

    /// The helper ends a resize that `cancelOptimize` names, as it ends a Convert to GIF: the
    /// reply goes with the cancelled error, so the app reports a cancel, and nothing is written.
    @Test func cancelOptimizeEndsAResizeInTheHelper() async throws {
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
            let request = VideoRequest(
                input: reading, output: writing, type: .mov, quality: .balanced, metadata: MetadataPolicy(),
                size: PixelSize(width: 1440, height: 810)
            )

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

    /// A size with an odd side is refused as an image downscale is, not as a failed write.
    @Test func aSizeWithAnOddSideCannotBeDownscaled() async throws {
        try await withFolder { folder in
            let input = folder.appending(path: "clip.mov")
            try await VideoFixture.write(to: input, VideoFixture.Options(width: 640, height: 360, frames: 3))

            await #expect(throws: EngineError.CannotResize(reason: "a video's size has even sides")) {
                try await resize(input, to: PixelSize(width: 321, height: 180))
            }
        }
    }

    /// The request carries the size and the crop over XPC, and none when it has none.
    @Test func theRequestCarriesTheSizeAndTheCrop() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "VideoResizeTests-\(UUID().uuidString)")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let sized = VideoRequest(
            input: handle, output: handle, type: .mp4, quality: .smallest, metadata: MetadataPolicy(),
            size: PixelSize(width: 1080, height: 1080), crop: PixelRect(x: 420, y: 0, width: 1080, height: 1080)
        )
        let plain = VideoRequest(input: handle, output: handle, type: .mp4, quality: .smallest, metadata: MetadataPolicy())

        let decoded = try #require(try roundTrip(sized))
        let decodedPlain = try #require(try roundTrip(plain))

        #expect(decoded.size == PixelSize(width: 1080, height: 1080))
        #expect(decoded.crop == PixelRect(x: 420, y: 0, width: 1080, height: 1080))
        #expect(decodedPlain.size == nil)
        #expect(decodedPlain.crop == nil)
        #expect(decoded.id == sized.id)
    }

    /// The facts of a video left as it is cross XPC with its shown size.
    @Test func theReplyCarriesTheShownSize() throws {
        let reply = VideoReply(.unchanged(.alreadyOptimal, VideoFacts(duration: 2, isHDR: false, width: 360, height: 640)))
        let data = try NSKeyedArchiver.archivedData(withRootObject: reply, requiringSecureCoding: true)
        let decoded = try #require(try NSKeyedUnarchiver.unarchivedObject(ofClass: VideoReply.self, from: data))

        #expect(decoded.outcome.facts.width == 360)
        #expect(decoded.outcome.facts.height == 640)
    }

    /// The request encoded and decoded again, as XPC does: a keyed archiver cannot take file
    /// handles, so a coder that keeps every value as it is stands in.
    private func roundTrip(_ request: VideoRequest) throws -> VideoRequest? {
        let coder = KeepingCoder()
        request.encode(with: coder)
        return VideoRequest(coder: coder)
    }
}

/// A keyed coder that keeps what it is given, objects as they are, and gives it back.
final class KeepingCoder: NSCoder {
    private var values: [String: Any] = [:]

    override var allowsKeyedCoding: Bool { true }
    override func encode(_ object: Any?, forKey key: String) { values[key] = object }
    override func encode(_ value: Bool, forKey key: String) { values[key] = value }
    override func encode(_ value: Int, forKey key: String) { values[key] = value }
    override func encode(_ value: Double, forKey key: String) { values[key] = value }
    override func containsValue(forKey key: String) -> Bool { values[key] != nil }
    override func decodeObject(forKey key: String) -> Any? { values[key] }
    override func decodeBool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    override func decodeInteger(forKey key: String) -> Int { values[key] as? Int ?? 0 }
    override func decodeDouble(forKey key: String) -> Double { values[key] as? Double ?? 0 }
}
