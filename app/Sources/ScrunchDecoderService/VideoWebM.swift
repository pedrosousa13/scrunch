import Accelerate
import AVFoundation
import Foundation
import ScrunchDecoderProtocol
import ScrunchEngine

/// Converts an MP4 or MOV to a WebM of AV1 video and Opus sound in the decoder helper (#130).
///
/// The helper has no file access: the app opens the video and an empty output file and passes
/// both as file handles, as for Convert to GIF (`VideoGIF`). The video is copied into the
/// helper's own temporary folder, which AVFoundation reads by URL; the folder is deleted at the
/// end. AVFoundation decodes every frame, upright, as BT.709 SDR (an HDR video's frames are
/// tone-mapped, as for a GIF), and the sound of all audio tracks mixed, at 48 kHz in one or two
/// channels; the engine's encoder (`WebmEncoder`) encodes them with rav1e and libopus, and writes
/// the WebM into the output as it goes, so the video is never held in memory. A video with no
/// audio track gives a WebM with none. Cancel stops the work at the next frame, in the helper or
/// in the engine; after Cancel or a failure the output is left empty.
public enum VideoWebM {
    /// What the helper hands the decoded frames and sound to: the engine's `WebmEncoder` in the
    /// app. The sound goes in first, then the frames.
    public protocol Encoder: Sendable {
        /// The next frame: 8-bit RGBA rows of the encoder's size, shown from `timestamp` seconds.
        func addFrame(rgba: Data, timestamp: Double) throws
        /// More sound: float samples at 48 kHz, interleaved when there are two channels.
        func addAudio(samples: [Float]) throws
        /// Completes the WebM in the output and returns its size in bytes.
        func finish() throws -> UInt64
    }

    /// Makes the encoder that writes into an output, for frames of a width and height at about
    /// a frame rate, with sound in one or two channels or none, at a preset, stopped by a
    /// cancellation.
    public typealias MakeEncoder = @Sendable (
        _ output: FileHandle, _ width: Int, _ height: Int, _ frameRate: Double, _ audioChannels: Int?,
        _ quality: QualityPreset, _ cancellation: Cancellation
    ) throws -> any Encoder

    /// The engine's rav1e and libopus encoder, at the app's speed.
    public static let engineEncoder: MakeEncoder = { output, width, height, frameRate, channels, quality, cancel in
        try WebmEncoder(
            output: output.fileDescriptor, width: UInt32(width), height: UInt32(height), frameRate: frameRate,
            audioChannels: channels.map(UInt8.init), quality: quality.engineQuality, cancellation: cancel
        )
    }

    /// The sample rate the engine takes the sound at: Opus's own.
    static let sampleRate = Int(webmSampleRate())

    /// The most sample frames handed to the encoder at once.
    private static let audioChunk = 48_000

    /// Converts the video `input` holds to a WebM, written into `output`, and returns its size.
    /// `work` is where the temporary copy goes. Once `cancellation` is cancelled, it throws at the
    /// next step, before the next frame is decoded, and leaves `output` empty, as a failure does.
    public static func convert(
        input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset,
        cancellation: Cancellation = Cancellation(), work: URL = FileManager.default.temporaryDirectory,
        encoder makeEncoder: MakeEncoder = engineEncoder
    ) async throws -> Int {
        guard type.isVideo else { throw Video.Failure.unreadable("\(type.rawValue) is not a video type") }
        let folder = work.appending(path: "webm-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "original.\(type == .mov ? "mov" : "mp4")")
        try Video.copy(from: input, to: source, cancellation: cancellation)
        try checkCancellation(cancellation)
        let asset = AVURLAsset(url: source)
        let video: AVAssetTrack
        let audio: [AVAssetTrack]
        let composition: AVMutableVideoComposition
        let rate: Float
        let channels: Int?
        do {
            let videos = try await asset.loadTracks(withMediaType: .video)
            guard videos.count == 1, let track = videos.first else {
                throw Video.Failure.unreadable("a video has one video track")
            }
            video = track
            audio = try await asset.loadTracks(withMediaType: .audio)
            rate = try await video.load(.nominalFrameRate)
            channels = try await Self.channels(of: audio)
            // Upright, at the video's frame rate, as BT.709 SDR: what the engine's AV1 track is.
            composition = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: asset)
            composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
            composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
            composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        } catch let failure as Video.Failure {
            throw failure
        } catch {
            throw Video.Failure.unreadable(error.localizedDescription)
        }
        let (width, height) = (Int(composition.renderSize.width.rounded()), Int(composition.renderSize.height.rounded()))
        guard width > 0, height > 0 else { throw Video.Failure.unreadable("the video has no size") }
        do {
            try output.truncate(atOffset: 0)
        } catch {
            throw Video.Failure.writeFailed(error.localizedDescription)
        }
        // The encoder writes into `output` as it goes: what it wrote is removed on any error.
        do {
            return try await encode(
                into: output, asset: asset, video: video, audio: audio, composition: composition,
                width: width, height: height, frameRate: Double(rate), channels: channels, quality: quality,
                cancellation: cancellation, makeEncoder: makeEncoder
            )
        } catch {
            try? output.truncate(atOffset: 0)
            throw error
        }
    }

    /// Makes the encoder, hands it the sound and then every frame, and returns the WebM's size.
    /// The encoder is released on return, before the caller cleans up after an error.
    private static func encode(
        into output: FileHandle, asset: AVAsset, video: AVAssetTrack, audio: [AVAssetTrack],
        composition: AVVideoComposition, width: Int, height: Int, frameRate: Double, channels: Int?,
        quality: QualityPreset, cancellation: Cancellation, makeEncoder: MakeEncoder
    ) async throws -> Int {
        let encoder = try makeEncoder(output, width, height, frameRate, channels, quality, cancellation)
        if let channels {
            try await addAudio(of: asset, tracks: audio, channels: channels, to: encoder, cancellation: cancellation)
        }
        try await addFrames(
            of: asset, track: video, composition: composition, width: width, height: height, to: encoder,
            cancellation: cancellation
        )
        try checkCancellation(cancellation)
        return Int(try encoder.finish())
    }

    /// Throws once `cancellation` is cancelled, or the task is.
    private static func checkCancellation(_ cancellation: Cancellation) throws {
        try Task.checkCancellation()
        if cancellation.isCancelled() { throw CancellationError() }
    }

    /// The channels the WebM's sound has: the first audio track's, at most two (more are mixed
    /// down to stereo). Nil with no audio track.
    private static func channels(of tracks: [AVAssetTrack]) async throws -> Int? {
        guard let first = tracks.first else { return nil }
        let format = try await first.load(.formatDescriptions).first
        let channels = format.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee.mChannelsPerFrame }
        return min(max(Int(channels ?? 2), 1), 2)
    }

    /// Hands every frame of `track`, as `composition` renders it, to `encoder` with its time.
    private static func addFrames(
        of asset: AVAsset, track: AVAssetTrack, composition: AVVideoComposition, width: Int, height: Int,
        to encoder: any Encoder, cancellation: Cancellation
    ) async throws {
        let reader = try makeReader(asset)
        let output = AVAssetReaderVideoCompositionOutput(videoTracks: [track], videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        output.videoComposition = composition
        output.alwaysCopiesSampleData = false
        try start(reader, with: output)
        defer { reader.cancelReading() }
        var last = -Double.infinity
        while let sample = output.copyNextSampleBuffer() {
            try checkCancellation(cancellation)
            guard let frame = CMSampleBufferGetImageBuffer(sample) else { continue }
            let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            // A frame at the time of the one before it shows nothing new.
            guard time.isFinite, time > last else { continue }
            guard let rgba = rgba(of: frame, width: width, height: height) else {
                throw Video.Failure.unreadable("a frame could not be read")
            }
            try encoder.addFrame(rgba: rgba, timestamp: max(time, 0))
            last = time
        }
        if reader.status == .failed {
            throw Video.Failure.unreadable(reader.error?.localizedDescription ?? "cannot read the frames")
        }
        guard last > -Double.infinity else { throw Video.Failure.unreadable("the video has no frames") }
    }

    /// Hands the sound of `tracks`, mixed, at 48 kHz in `channels` channels, to `encoder`.
    private static func addAudio(
        of asset: AVAsset, tracks: [AVAssetTrack], channels: Int, to encoder: any Encoder, cancellation: Cancellation
    ) async throws {
        let reader = try makeReader(asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        output.alwaysCopiesSampleData = false
        try start(reader, with: output)
        defer { reader.cancelReading() }
        var pending: [Float] = []
        while let sample = output.copyNextSampleBuffer() {
            try checkCancellation(cancellation)
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            var samples = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
            let status = samples.withUnsafeMutableBytes { bytes in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: bytes.baseAddress!)
            }
            guard status == kCMBlockBufferNoErr else { throw Video.Failure.unreadable("the sound could not be read") }
            pending += samples
            if pending.count >= audioChunk * channels {
                try encoder.addAudio(samples: pending)
                pending.removeAll(keepingCapacity: true)
            }
        }
        if reader.status == .failed {
            throw Video.Failure.unreadable(reader.error?.localizedDescription ?? "cannot read the sound")
        }
        if !pending.isEmpty { try encoder.addAudio(samples: pending) }
    }

    private static func makeReader(_ asset: AVAsset) throws -> AVAssetReader {
        do {
            return try AVAssetReader(asset: asset)
        } catch {
            throw Video.Failure.unreadable(error.localizedDescription)
        }
    }

    private static func start(_ reader: AVAssetReader, with output: AVAssetReaderOutput) throws {
        guard reader.canAdd(output) else { throw Video.Failure.unreadable("cannot read a track") }
        reader.add(output)
        guard reader.startReading() else {
            throw Video.Failure.unreadable(reader.error?.localizedDescription ?? "cannot read")
        }
    }

    /// `frame`, 32-bit BGRA of `width` x `height`, as RGBA rows with no padding. A video frame is
    /// opaque.
    private static func rgba(of frame: CVPixelBuffer, width: Int, height: Int) -> Data? {
        guard CVPixelBufferGetPixelFormatType(frame) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetWidth(frame) == width, CVPixelBufferGetHeight(frame) == height,
              CVPixelBufferLockBaseAddress(frame, .readOnly) == kCVReturnSuccess
        else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(frame) else { return nil }
        var data = Data(count: width * height * 4)
        let permuted = data.withUnsafeMutableBytes { bytes -> Bool in
            var source = vImage_Buffer(
                data: base, height: vImagePixelCount(height), width: vImagePixelCount(width),
                rowBytes: CVPixelBufferGetBytesPerRow(frame)
            )
            var destination = vImage_Buffer(
                data: bytes.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width),
                rowBytes: width * 4
            )
            // BGRA to RGBA.
            return vImagePermuteChannels_ARGB8888(&source, &destination, [2, 1, 0, 3], vImage_Flags(kvImageNoFlags))
                == kvImageNoError
        }
        return permuted ? data : nil
    }
}

extension WebmEncoder: VideoWebM.Encoder {}
