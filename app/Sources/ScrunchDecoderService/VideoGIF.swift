import AVFoundation
import CoreGraphics
import Foundation
import ScrunchDecoderProtocol
import ScrunchEngine

/// Converts an MP4 or MOV to an animated GIF in the decoder helper (#126).
///
/// The helper has no file access: the app opens the video and an empty output file and passes
/// both as file handles, as for a video shrink (`Video`). The video is copied into the helper's
/// own temporary folder, which AVFoundation reads by URL; the folder is deleted at the end.
/// The engine's plan (`gifPlan`) says which frames to take and at what size: the video's frame
/// rate capped at 15 fps, its longest side at most 800 px, upright, never upscaled. AVFoundation
/// decodes those frames, and the engine's gifski encoder (`GifEncoder`) makes the GIF, which
/// loops forever. Audio is dropped. An HDR video's frames are tone-mapped to SDR, as a GIF has
/// no HDR. A video longer than `DecoderHelper.gifMaximumDuration` is refused. Nothing is written
/// to the output until the GIF is whole, and Cancel stops the work at the next frame.
public enum VideoGIF {
    /// Why a video that AVFoundation reads gave no GIF.
    public enum Failure: Error, Equatable {
        /// The video is longer than `DecoderHelper.gifMaximumDuration`; its length in seconds.
        case tooLong(Double)
        /// The engine could make no GIF plan for the video.
        case cannotMakeGIF(String)

        public var message: String {
            switch self {
            case let .tooLong(seconds):
                "the video is \(Int(seconds.rounded(.up))) s long; a GIF is made of at most "
                    + "\(Int(DecoderHelper.gifMaximumDuration)) s of video"
            case let .cannotMakeGIF(reason): "cannot make the GIF: \(reason)"
            }
        }
    }

    /// What the helper hands the decoded frames to: the engine's `GifEncoder` in the app.
    public protocol Encoder: Sendable {
        /// The next frame: 8-bit RGBA rows of the plan's size, shown from `timestamp` seconds.
        func addFrame(rgba: Data, timestamp: Double) throws
        /// The GIF.
        func finish() throws -> Data
    }

    /// Makes the encoder for frames of a width and height, at a preset.
    public typealias MakeEncoder = @Sendable (_ width: Int, _ height: Int, _ quality: QualityPreset) throws -> any Encoder

    /// The engine's gifski encoder.
    public static let engineEncoder: MakeEncoder = { width, height, quality in
        try GifEncoder(width: UInt32(width), height: UInt32(height), quality: quality.engineQuality)
    }

    /// Converts the video `input` holds to a GIF, written into `output`, and returns its size.
    /// `work` is where the temporary copy goes. Once `cancellation` is cancelled, it throws at
    /// the next step, before the next frame is decoded, and writes nothing.
    public static func convert(
        input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset,
        cancellation: Cancellation = Cancellation(), work: URL = FileManager.default.temporaryDirectory,
        encoder makeEncoder: MakeEncoder = engineEncoder
    ) async throws -> Int {
        guard type.isVideo else { throw Video.Failure.unreadable("\(type.rawValue) is not a video type") }
        let folder = work.appending(path: "gif-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "original.\(type == .mov ? "mov" : "mp4")")
        try Video.copy(from: input, to: source, cancellation: cancellation)
        try checkCancellation(cancellation)
        let asset = AVURLAsset(url: source)
        let plan = try await plan(of: asset)
        let encoder = try makeEncoder(Int(plan.width), Int(plan.height), quality)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: Int(plan.width), height: Int(plan.height))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        // A GIF has no HDR: an HDR video's frames are tone-mapped to SDR (#126).
        generator.dynamicRangePolicy = .forceSDR
        let times = plan.timestamps.map { CMTime(seconds: $0, preferredTimescale: 600) }
        var index = 0
        for await result in generator.images(for: times) {
            try Task.checkCancellation()
            try checkCancellation(cancellation)
            let image: CGImage
            do {
                image = try result.image
            } catch {
                throw Video.Failure.unreadable(error.localizedDescription)
            }
            guard index < plan.timestamps.count,
                  let rgba = rgba(of: image, width: Int(plan.width), height: Int(plan.height))
            else { throw Video.Failure.unreadable("a frame could not be read") }
            try encoder.addFrame(rgba: rgba, timestamp: plan.timestamps[index])
            index += 1
        }
        guard index == plan.timestamps.count else { throw Video.Failure.unreadable("frames are missing") }
        try checkCancellation(cancellation)
        let gif = try encoder.finish()
        do {
            try output.truncate(atOffset: 0)
            try output.write(contentsOf: gif)
        } catch {
            throw Video.Failure.writeFailed(error.localizedDescription)
        }
        return gif.count
    }

    /// Throws once `cancellation` is cancelled.
    private static func checkCancellation(_ cancellation: Cancellation) throws {
        if cancellation.isCancelled() { throw CancellationError() }
    }

    /// The engine's plan for `asset`'s one video track, from its size as it shows, upright, its
    /// duration and its frame rate.
    private static func plan(of asset: AVAsset) async throws -> GifPlan {
        let track: AVAssetTrack
        let size: CGSize
        let transform: CGAffineTransform
        let rate: Float
        let duration: CMTime
        do {
            let videos = try await asset.loadTracks(withMediaType: .video)
            guard videos.count == 1, let video = videos.first else {
                throw Video.Failure.unreadable("a video has one video track")
            }
            track = video
            (size, transform, rate) = try await track.load(.naturalSize, .preferredTransform, .nominalFrameRate)
            duration = try await asset.load(.duration)
        } catch let failure as Video.Failure {
            throw failure
        } catch {
            throw Video.Failure.unreadable(error.localizedDescription)
        }
        let upright = CGRect(origin: .zero, size: size).applying(transform).size
        return try plan(
            width: UInt32(abs(upright.width).rounded()), height: UInt32(abs(upright.height).rounded()),
            duration: duration.seconds, frameRate: Double(rate)
        )
    }

    /// The engine's plan for a video of this upright size, duration and frame rate. Throws
    /// `.tooLong` past `DecoderHelper.gifMaximumDuration`, and `.cannotMakeGIF` when the engine
    /// makes no plan.
    static func plan(width: UInt32, height: UInt32, duration: Double, frameRate: Double) throws(Failure) -> GifPlan {
        // A longer video is never offered Convert to GIF; its frames would not fit in memory.
        if duration > DecoderHelper.gifMaximumDuration { throw .tooLong(duration) }
        do {
            return try gifPlan(width: width, height: height, duration: duration, frameRate: frameRate)
        } catch let EngineError.CannotMakeGif(reason) {
            throw .cannotMakeGIF(reason)
        } catch {
            throw .cannotMakeGIF("\(error)")
        }
    }

    /// `image` drawn at `width` x `height` as 8-bit RGBA in sRGB. A video frame is opaque, so
    /// the premultiplied pixels are the plain ones.
    private static func rgba(of image: CGImage, width: Int, height: Int) -> Data? {
        var data = Data(count: width * height * 4)
        let drawn = data.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(
                data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? data : nil
    }
}

extension GifEncoder: VideoGIF.Encoder {}
