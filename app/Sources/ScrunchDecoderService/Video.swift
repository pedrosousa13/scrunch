import AVFoundation
import Foundation
import ScrunchDecoderProtocol
import class ScrunchEngine.Cancellation
import enum ScrunchEngine.EngineError
import Synchronization
import VideoToolbox

/// Shrinks an MP4 or MOV in the decoder helper (#125), with AVFoundation and VideoToolbox.
///
/// The helper has no file access: the app opens the video and an empty output file and passes
/// both as file handles. AVFoundation reads and writes files by URL, so the video is copied from
/// its handle into the helper's own temporary folder, worked on there, and the result copied to
/// the output handle; the folder is deleted at the end.
///
/// At Balanced and Smallest the video track is encoded again with HEVC at the preset's quality
/// (`VideoQuality`), then with H.264 when the HEVC result is not smaller or misses the preset's
/// SSIMULACRA2 target on a sampled frame (`VideoFrameScore`). The first result that is smaller
/// and meets the target is written; with none, nothing is written. At Lossless the samples are
/// only copied into a new file of the same container. Either way the container stays (.mov or
/// .mp4), audio tracks are copied as they are, the video track's preferred transform is kept,
/// and the movie's metadata is what the Metadata policy keeps. Other tracks (timecode, timed
/// metadata) are not kept. An HDR video (a PQ or HLG transfer) is left as it is at Balanced and
/// Smallest, as an HDR HEIC is: the 8-bit encode would flatten it.
public enum Video {
    public enum Failure: Error, Equatable {
        /// The file is not a video AVFoundation reads, or has no video track.
        case unreadable(String)
        /// AVFoundation could not write the result.
        case writeFailed(String)

        public var message: String {
            switch self {
            case let .unreadable(reason): "not a video Scrunch reads: \(reason)"
            case let .writeFailed(reason): "could not write the video: \(reason)"
            }
        }
    }

    /// Shrinks the video `input` holds into `output`, which must be empty. Writes to `output`
    /// only when the outcome is `.shrunk`. `work` is where the temporary copies go. Once
    /// `cancellation` is cancelled (#133), it throws at the next chunk of the input's copy, frame
    /// or scored sample, and writes nothing.
    public static func shrink(
        input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset, metadata: MetadataPolicy,
        table: VideoQuality = .calibrated, cancellation: Cancellation = Cancellation(),
        work: URL = FileManager.default.temporaryDirectory
    ) async throws -> VideoOutcome {
        guard type.isVideo else { throw Failure.unreadable("\(type.rawValue) is not a video type") }
        let folder = work.appending(path: "video-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (fileExtension, fileType) = container(of: type)
        let source = folder.appending(path: "original.\(fileExtension)")
        try copy(from: input, to: source, cancellation: cancellation)
        let originalSize = try size(of: source)
        let asset = AVURLAsset(url: source)
        let tracks = try await Tracks(asset)
        let facts = VideoFacts(
            duration: try await asset.load(.duration).seconds, isHDR: tracks.isHDR, hasAudio: !tracks.audio.isEmpty,
            width: tracks.shown.width, height: tracks.shown.height
        )

        var candidates: [(codec: VideoQuality.Codec?, quality: Double?)] = [(nil, nil)]
        if quality != .lossless {
            if tracks.isHDR { return .unchanged(.hdr, facts) }
            candidates = VideoQuality.Codec.allCases.map { ($0, table.value(for: quality, codec: $0)) }
        }
        for (index, candidate) in candidates.enumerated() {
            let result = folder.appending(path: "result-\(index).\(fileExtension)")
            if let codec = candidate.codec {
                guard let value = candidate.quality else { continue }
                try await write(
                    tracks, of: asset, to: result, as: fileType, encoding: (codec, value), metadata: metadata,
                    cancellation: cancellation
                )
            } else {
                try await write(
                    tracks, of: asset, to: result, as: fileType, encoding: nil, metadata: metadata, cancellation: cancellation
                )
            }
            let resultSize = try size(of: result)
            guard resultSize < originalSize else { continue }
            let shrunk = AVURLAsset(url: result)
            var scores: [Double] = []
            if let target = VideoQuality.target(for: quality) {
                scores = try await VideoFrameScore.scores(
                    of: shrunk, against: asset, target: target, cancellation: cancellation
                )
                guard scores.allSatisfy({ $0 >= target }) else { continue }
            }
            // A Cancel while the frames were scored: nothing is written.
            if cancellation.isCancelled() { throw CancellationError() }
            try copy(from: result, to: output)
            return .shrunk(try await describe(shrunk, size: resultSize, scores: scores))
        }
        return .unchanged(.alreadyOptimal, facts)
    }

    /// Encodes the video `input` holds again at `size` into `output`, which must be empty, cropped
    /// to `crop` first when given (#129): the capsule's minus button and Crop. Both are as the
    /// picture shows, upright; `size` has even sides. The video track is encoded with HEVC at
    /// `quality`'s value (`VideoQuality`), or at the highest quality at Lossless, which cannot copy
    /// the samples of a new size, and is always written: the user asked for the size. The
    /// container, the audio tracks, the preferred transform and the metadata `metadata` keeps
    /// stay, as for `shrink`. An HDR video is refused, as an HDR image's downscale is: the 8-bit
    /// encode would flatten it. `work` is where the temporary copies go. Once `cancellation` is
    /// cancelled, it throws at the next frame and writes nothing.
    public static func resize(
        input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset, metadata: MetadataPolicy,
        size: PixelSize, crop: PixelRect?, table: VideoQuality = .calibrated,
        cancellation: Cancellation = Cancellation(), work: URL = FileManager.default.temporaryDirectory
    ) async throws -> VideoResult {
        guard type.isVideo else { throw EngineError.CannotResize(reason: "\(type.rawValue) is not a video type") }
        guard size.width >= 2, size.height >= 2, size.width.isMultiple(of: 2), size.height.isMultiple(of: 2) else {
            throw EngineError.CannotResize(reason: "a video's size has even sides")
        }
        let folder = work.appending(path: "resize-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (fileExtension, fileType) = container(of: type)
        let source = folder.appending(path: "original.\(fileExtension)")
        try copy(from: input, to: source, cancellation: cancellation)
        let asset = AVURLAsset(url: source)
        let tracks = try await Tracks(asset)
        if tracks.isHDR { throw EngineError.CannotResize(reason: "it is an HDR video") }
        let whole = PixelRect(x: 0, y: 0, width: tracks.shown.width, height: tracks.shown.height)
        let kept = crop ?? whole
        guard kept.width > 0, kept.height > 0, kept.x >= 0, kept.y >= 0, kept.x + kept.width <= whole.width,
              kept.y + kept.height <= whole.height
        else { throw EngineError.CannotResize(reason: "the crop is not inside the video") }
        let result = folder.appending(path: "result.\(fileExtension)")
        try await write(
            tracks, of: asset, to: result, as: fileType,
            encoding: (.hevc, table.value(for: quality, codec: .hevc) ?? 1), metadata: metadata,
            resize: tracks.stored(crop: kept, size: size), cancellation: cancellation
        )
        try copy(from: result, to: output)
        return try await describe(AVURLAsset(url: result), size: try Self.size(of: result), scores: [])
    }

    /// Writes the video `input` holds into `output`, which must be empty, again without its audio
    /// tracks (#127): the video track's samples are copied as they are, with its preferred
    /// transform, in the same container, and the movie keeps the metadata `metadata` keeps.
    /// Returns the new file's size. `work` is where the temporary copies go. Once `cancellation`
    /// is cancelled (#133), it throws at the next sample and writes nothing.
    public static func removeAudio(
        input: FileHandle, output: FileHandle, type: ImageType, metadata: MetadataPolicy,
        cancellation: Cancellation = Cancellation(), work: URL = FileManager.default.temporaryDirectory
    ) async throws -> Int {
        guard type.isVideo else { throw Failure.unreadable("\(type.rawValue) is not a video type") }
        let folder = work.appending(path: "silent-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (fileExtension, fileType) = container(of: type)
        let source = folder.appending(path: "original.\(fileExtension)")
        try copy(from: input, to: source, cancellation: cancellation)
        let asset = AVURLAsset(url: source)
        let result = folder.appending(path: "result.\(fileExtension)")
        try await write(
            try await Tracks(asset), of: asset, to: result, as: fileType, encoding: nil,
            metadata: metadata, keepsAudio: false, cancellation: cancellation
        )
        try copy(from: result, to: output)
        return try size(of: result)
    }

    /// Encodes the video track of the file at `source` again with `codec` at `quality` into a
    /// new file at `url`, as `shrink` does, keeping no metadata: for the calibration benchmark
    /// (`VideoQualityCalibrationTests`), which must measure the encode the app makes.
    static func encode(_ source: URL, to url: URL, as fileType: AVFileType, codec: VideoQuality.Codec, quality: Double) async throws {
        let asset = AVURLAsset(url: source)
        try await write(
            try await Tracks(asset), of: asset, to: url, as: fileType, encoding: (codec, quality), metadata: MetadataPolicy()
        )
    }

    /// The tracks a result keeps: the one video track and every audio track.
    private struct Tracks {
        let video: AVAssetTrack
        let audio: [AVAssetTrack]
        let videoFormat: CMFormatDescription
        let audioFormats: [CMFormatDescription?]
        let size: CGSize
        let transform: CGAffineTransform
        let isHDR: Bool
        /// The width and height as the picture shows, after `transform`.
        let shown: PixelSize

        init(_ asset: AVAsset) async throws {
            let videos: [AVAssetTrack]
            do {
                videos = try await asset.loadTracks(withMediaType: .video)
                audio = try await asset.loadTracks(withMediaType: .audio)
            } catch {
                throw Failure.unreadable(error.localizedDescription)
            }
            guard videos.count == 1, let video = videos.first,
                  let format = try await video.load(.formatDescriptions).first
            else { throw Failure.unreadable("a video has one video track") }
            self.video = video
            videoFormat = format
            audioFormats = try await audio.asyncMap { try await $0.load(.formatDescriptions).first }
            size = try await video.load(.naturalSize)
            transform = try await video.load(.preferredTransform)
            let upright = CGRect(origin: .zero, size: size).applying(transform).size
            shown = PixelSize(width: Int(abs(upright.width).rounded()), height: Int(abs(upright.height).rounded()))
            let transfer = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction)
            isHDR = transfer.map { transfer in
                [kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG, kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ]
                    .contains { CFEqual($0, transfer) }
            } ?? false
        }

        /// `crop` and `size`, as the picture shows, in the video track's pixels as stored (#129).
        func stored(crop: PixelRect, size: PixelSize) -> Resize {
            let bounds = CGRect(origin: .zero, size: self.size).applying(transform)
            // From the stored pixels to the shown ones, from the shown picture's top left corner.
            let toShown = transform.concatenating(CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
            let toStored = toShown.inverted()
            let rect = CGRect(x: crop.x, y: crop.y, width: crop.width, height: crop.height).applying(toStored).standardized
            let scaled = CGRect(x: 0, y: 0, width: size.width, height: size.height).applying(toStored).standardized
            return Resize(crop: rect, width: Int(scaled.width.rounded()), height: Int(scaled.height.rounded()))
        }
    }

    /// Writes `tracks` of `asset` into a new file at `url`: the video encoded again with
    /// `encoding`'s codec and quality, or its samples copied when `encoding` is nil, the audio
    /// copied unless `keepsAudio` is false (#127), and the metadata `metadata` keeps. With
    /// `resize` (#129), and an `encoding`, each frame is cropped and scaled first. Once
    /// `cancellation` is cancelled, it stops at the next sample and throws `CancellationError`.
    private static func write(
        _ tracks: Tracks, of asset: AVAsset, to url: URL, as fileType: AVFileType,
        encoding: (codec: VideoQuality.Codec, quality: Double)?, metadata policy: MetadataPolicy, keepsAudio: Bool = true,
        resize: Resize? = nil, cancellation: Cancellation? = nil
    ) async throws {
        let reader: AVAssetReader
        let writer: AVAssetWriter
        do {
            reader = try AVAssetReader(asset: asset)
            writer = try AVAssetWriter(outputURL: url, fileType: fileType)
        } catch {
            throw Failure.writeFailed(error.localizedDescription)
        }
        writer.metadata = kept(try await asset.load(.metadata), by: policy)
        var pairs: [(AVAssetReaderOutput, AVAssetWriterInput)] = []
        let videoInput: AVAssetWriterInput
        let videoOutput: AVAssetReaderTrackOutput
        var scaler: Scaler?
        if let encoding {
            videoOutput = AVAssetReaderTrackOutput(track: tracks.video, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            ])
            let (width, height) = resize.map { ($0.width, $0.height) } ?? (Int(tracks.size.width), Int(tracks.size.height))
            videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: encoding.codec.type, AVVideoWidthKey: width, AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [AVVideoQualityKey: encoding.quality],
            ])
            if let resize { scaler = try Scaler(resize, input: videoInput) }
        } else {
            videoOutput = AVAssetReaderTrackOutput(track: tracks.video, outputSettings: nil)
            videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: tracks.videoFormat)
        }
        videoInput.transform = tracks.transform
        pairs.append((videoOutput, videoInput))
        for (track, format) in zip(tracks.audio, tracks.audioFormats) where keepsAudio {
            pairs.append((
                AVAssetReaderTrackOutput(track: track, outputSettings: nil),
                AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: format)
            ))
        }
        for (output, input) in pairs {
            output.alwaysCopiesSampleData = false
            input.expectsMediaDataInRealTime = false
            guard reader.canAdd(output), writer.canAdd(input) else { throw Failure.writeFailed("cannot copy a track") }
            reader.add(output)
            writer.add(input)
        }
        guard reader.startReading() else { throw Failure.unreadable(reader.error?.localizedDescription ?? "cannot read") }
        guard writer.startWriting() else { throw Failure.writeFailed(writer.error?.localizedDescription ?? "cannot write") }
        writer.startSession(atSourceTime: .zero)
        let appended = await withTaskGroup(of: Bool.self) { group in
            for (output, input) in pairs {
                let pair = Pair(
                    output: output, input: input, scaler: input === videoInput ? scaler : nil, cancellation: cancellation
                )
                group.addTask { await pair.copy() }
            }
            return await group.reduce(true) { $0 && $1 }
        }
        let cancelled = cancellation?.isCancelled() == true
        guard appended, reader.status != .failed, !cancelled else {
            writer.cancelWriting()
            reader.cancelReading()
            if cancelled { throw CancellationError() }
            throw Failure.writeFailed(writer.error?.localizedDescription ?? reader.error?.localizedDescription ?? "cannot copy")
        }
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw Failure.writeFailed(writer.error?.localizedDescription ?? "cannot finish the file")
        }
    }

    /// One track's samples from the reader to the writer.
    private struct Pair: @unchecked Sendable {
        let output: AVAssetReaderOutput
        let input: AVAssetWriterInput
        /// Crops and scales each frame first (#129).
        let scaler: Scaler?
        /// Stops the copy at the next sample once cancelled (#129).
        let cancellation: Cancellation?

        /// Appends every sample, as the writer is ready for them; false when one fails or the
        /// copy is cancelled.
        func copy() async -> Bool {
            await withCheckedContinuation { continuation in
                let done = Mutex(false)
                let finish: @Sendable (Bool) -> Void = { ok in
                    guard done.withLock({ old in defer { old = true }; return !old }) else { return }
                    input.markAsFinished()
                    continuation.resume(returning: ok)
                }
                input.requestMediaDataWhenReady(on: DispatchQueue(label: "Video.copy")) {
                    while input.isReadyForMoreMediaData {
                        if cancellation?.isCancelled() == true { return finish(false) }
                        guard let sample = output.copyNextSampleBuffer() else { return finish(true) }
                        let appended = scaler.map { $0.append(sample) } ?? input.append(sample)
                        guard appended else { return finish(false) }
                    }
                }
            }
        }
    }

    /// A crop and a size for the video track's frames (#129), in its pixels as stored: before its
    /// preferred transform.
    struct Resize: Equatable {
        /// The part of each frame to keep.
        let crop: CGRect
        /// The size it is scaled to.
        let width: Int
        let height: Int
    }

    /// Crops and scales each frame of a video track (`Resize`) with VideoToolbox, and appends it
    /// to the writer's input at the frame's time.
    private final class Scaler: @unchecked Sendable {
        private let resize: Resize
        private let adaptor: AVAssetWriterInputPixelBufferAdaptor
        private let session: VTPixelTransferSession

        init(_ resize: Resize, input: AVAssetWriterInput) throws {
            self.resize = resize
            adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: resize.width, kCVPixelBufferHeightKey as String: resize.height,
            ])
            var session: VTPixelTransferSession?
            guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session) == noErr, let session else {
                throw Failure.writeFailed("cannot scale the video")
            }
            // The source's clean aperture, set to the crop on each frame, scaled to the whole
            // destination.
            VTSessionSetProperty(
                session, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_CropSourceToCleanAperture
            )
            self.session = session
        }

        deinit {
            VTPixelTransferSessionInvalidate(session)
        }

        /// Appends `sample`'s frame, cropped and scaled; false when it cannot.
        func append(_ sample: CMSampleBuffer) -> Bool {
            // A sample with no frame, as a marker, has nothing to show.
            guard let frame = CMSampleBufferGetImageBuffer(sample) else { return true }
            guard let pool = adaptor.pixelBufferPool else { return false }
            var scaled: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &scaled) == kCVReturnSuccess, let scaled else { return false }
            // The clean aperture's offsets are from the frame's centre.
            let (width, height) = (CGFloat(CVPixelBufferGetWidth(frame)), CGFloat(CVPixelBufferGetHeight(frame)))
            let crop = resize.crop
            let aperture = [
                kCVImageBufferCleanApertureWidthKey: crop.width, kCVImageBufferCleanApertureHeightKey: crop.height,
                kCVImageBufferCleanApertureHorizontalOffsetKey: crop.midX - width / 2,
                kCVImageBufferCleanApertureVerticalOffsetKey: crop.midY - height / 2,
            ] as CFDictionary
            CVBufferSetAttachment(frame, kCVImageBufferCleanApertureKey, aperture, .shouldPropagate)
            guard VTPixelTransferSessionTransferImage(session, from: frame, to: scaled) == noErr else { return false }
            CVBufferRemoveAttachment(scaled, kCVImageBufferCleanApertureKey)
            for key in [kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey, kCVImageBufferYCbCrMatrixKey] {
                if let value = CVBufferCopyAttachment(frame, key, nil) {
                    CVBufferSetAttachment(scaled, key, value, .shouldPropagate)
                }
            }
            return adaptor.append(scaled, withPresentationTime: CMSampleBufferGetPresentationTimeStamp(sample))
        }
    }

    /// The movie metadata `policy` keeps: none, unless Keep other metadata is on; then all but
    /// the location while Remove location is on. The track's preferred transform is not
    /// metadata: it is always kept.
    static func kept(_ items: [AVMetadataItem], by policy: MetadataPolicy) -> [AVMetadataItem] {
        guard policy.keepOther else { return [] }
        guard policy.removeLocation else { return items }
        return items.filter { !isLocation($0) }
    }

    /// Whether `item` holds a location: the common location key, a QuickTime metadata key under
    /// "com.apple.quicktime.location." (ISO 6709, the location name, body, note, role, date or
    /// accuracy), the user data "©xyz" (ISO 6709) or the 3GPP location.
    static func isLocation(_ item: AVMetadataItem) -> Bool {
        if item.commonKey == .commonKeyLocation { return true }
        if let identifier = item.identifier, locationIdentifiers.contains(identifier) { return true }
        return item.keySpace == .quickTimeMetadata && (item.key as? String)?.hasPrefix("com.apple.quicktime.location.") == true
    }

    private static let locationIdentifiers: Set<AVMetadataIdentifier> = [
        .commonIdentifierLocation, .quickTimeUserDataLocationISO6709, .identifier3GPUserDataLocation,
    ]

    /// The result as `VideoResult` describes it.
    private static func describe(_ asset: AVAsset, size: Int, scores: [Double]) async throws -> VideoResult {
        let tracks = try await Tracks(asset)
        return VideoResult(
            size: size, codec: fourCharacterCode(CMFormatDescriptionGetMediaSubType(tracks.videoFormat)), scores: scores,
            duration: try await asset.load(.duration).seconds, width: tracks.shown.width, height: tracks.shown.height,
            hasAudio: !tracks.audio.isEmpty, isHDR: tracks.isHDR
        )
    }

    private static func fourCharacterCode(_ code: FourCharCode) -> String {
        String(decoding: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }, as: UTF8.self)
    }

    /// The file extension and container a video of `type`, an MP4 or a MOV, is written in.
    private static func container(of type: ImageType) -> (fileExtension: String, fileType: AVFileType) {
        type == .mov ? ("mov", .mov) : ("mp4", .mp4)
    }

    private static func size(of url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.size] as? Int) ?? 0
    }

    private static let chunk = 4 << 20

    /// Copies everything `handle` holds, from its start, into a new file at `url`. Once
    /// `cancellation` is cancelled (#133), it throws `CancellationError` before the next chunk.
    static func copy(from handle: FileHandle, to url: URL, cancellation: Cancellation? = nil) throws {
        guard FileManager.default.createFile(atPath: url.path(percentEncoded: false), contents: nil) else {
            throw Failure.writeFailed("cannot make a temporary file")
        }
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        do {
            try handle.seek(toOffset: 0)
            while cancellation?.isCancelled() != true, let data = try handle.read(upToCount: chunk), !data.isEmpty {
                try file.write(contentsOf: data)
            }
        } catch {
            throw Failure.unreadable(error.localizedDescription)
        }
        if cancellation?.isCancelled() == true { throw CancellationError() }
    }

    /// Writes the file at `url` into `handle`, from its start.
    private static func copy(from url: URL, to handle: FileHandle) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        do {
            try handle.truncate(atOffset: 0)
            while let data = try file.read(upToCount: chunk), !data.isEmpty {
                try handle.write(contentsOf: data)
            }
        } catch {
            throw Failure.writeFailed(error.localizedDescription)
        }
    }
}

private extension Array {
    func asyncMap<T>(_ transform: (Element) async throws -> T) async rethrows -> [T] {
        var results: [T] = []
        for element in self { results.append(try await transform(element)) }
        return results
    }
}
