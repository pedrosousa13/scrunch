import AVFoundation
import Foundation
import ScrunchDecoderProtocol
import Synchronization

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
    /// only when the outcome is `.shrunk`. `work` is where the temporary copies go.
    public static func shrink(
        input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset, metadata: MetadataPolicy,
        table: VideoQuality = .calibrated, work: URL = FileManager.default.temporaryDirectory
    ) async throws -> VideoOutcome {
        guard type.isVideo else { throw Failure.unreadable("\(type.rawValue) is not a video type") }
        let folder = work.appending(path: "video-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (fileExtension, fileType) = container(of: type)
        let source = folder.appending(path: "original.\(fileExtension)")
        try copy(from: input, to: source)
        let originalSize = try size(of: source)
        let asset = AVURLAsset(url: source)
        let tracks = try await Tracks(asset)
        let facts = VideoFacts(
            duration: try await asset.load(.duration).seconds, isHDR: tracks.isHDR, hasAudio: !tracks.audio.isEmpty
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
                try await write(tracks, of: asset, to: result, as: fileType, encoding: (codec, value), metadata: metadata)
            } else {
                try await write(tracks, of: asset, to: result, as: fileType, encoding: nil, metadata: metadata)
            }
            let resultSize = try size(of: result)
            guard resultSize < originalSize else { continue }
            let shrunk = AVURLAsset(url: result)
            var scores: [Double] = []
            if let target = VideoQuality.target(for: quality) {
                scores = try await VideoFrameScore.scores(of: shrunk, against: asset, target: target)
                guard scores.allSatisfy({ $0 >= target }) else { continue }
            }
            try copy(from: result, to: output)
            return .shrunk(try await describe(shrunk, size: resultSize, scores: scores))
        }
        return .unchanged(.alreadyOptimal, facts)
    }

    /// Writes the video `input` holds into `output`, which must be empty, again without its audio
    /// tracks (#127): the video track's samples are copied as they are, with its preferred
    /// transform, in the same container, and the movie keeps the metadata `metadata` keeps.
    /// Returns the new file's size. `work` is where the temporary copies go.
    public static func removeAudio(
        input: FileHandle, output: FileHandle, type: ImageType, metadata: MetadataPolicy,
        work: URL = FileManager.default.temporaryDirectory
    ) async throws -> Int {
        guard type.isVideo else { throw Failure.unreadable("\(type.rawValue) is not a video type") }
        let folder = work.appending(path: "silent-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (fileExtension, fileType) = container(of: type)
        let source = folder.appending(path: "original.\(fileExtension)")
        try copy(from: input, to: source)
        let asset = AVURLAsset(url: source)
        let result = folder.appending(path: "result.\(fileExtension)")
        try await write(
            try await Tracks(asset), of: asset, to: result, as: fileType, encoding: nil,
            metadata: metadata, keepsAudio: false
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
            let transfer = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction)
            isHDR = transfer.map { transfer in
                [kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG, kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ]
                    .contains { CFEqual($0, transfer) }
            } ?? false
        }
    }

    /// Writes `tracks` of `asset` into a new file at `url`: the video encoded again with
    /// `encoding`'s codec and quality, or its samples copied when `encoding` is nil, the audio
    /// copied unless `keepsAudio` is false (#127), and the metadata `metadata` keeps.
    private static func write(
        _ tracks: Tracks, of asset: AVAsset, to url: URL, as fileType: AVFileType,
        encoding: (codec: VideoQuality.Codec, quality: Double)?, metadata policy: MetadataPolicy, keepsAudio: Bool = true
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
        if let encoding {
            videoOutput = AVAssetReaderTrackOutput(track: tracks.video, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            ])
            videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: encoding.codec.type,
                AVVideoWidthKey: Int(tracks.size.width), AVVideoHeightKey: Int(tracks.size.height),
                AVVideoCompressionPropertiesKey: [AVVideoQualityKey: encoding.quality],
            ])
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
                let pair = Pair(output: output, input: input)
                group.addTask { await pair.copy() }
            }
            return await group.reduce(true) { $0 && $1 }
        }
        guard appended, reader.status != .failed else {
            writer.cancelWriting()
            reader.cancelReading()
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

        /// Appends every sample, as the writer is ready for them; false when one fails.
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
                        guard let sample = output.copyNextSampleBuffer() else { return finish(true) }
                        guard input.append(sample) else { return finish(false) }
                    }
                }
            }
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
            duration: try await asset.load(.duration).seconds, width: Int(tracks.size.width),
            height: Int(tracks.size.height), hasAudio: !tracks.audio.isEmpty, isHDR: tracks.isHDR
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

    /// Copies everything `handle` holds, from its start, into a new file at `url`.
    static func copy(from handle: FileHandle, to url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path(percentEncoded: false), contents: nil) else {
            throw Failure.writeFailed("cannot make a temporary file")
        }
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        do {
            try handle.seek(toOffset: 0)
            while let data = try handle.read(upToCount: chunk), !data.isEmpty {
                try file.write(contentsOf: data)
            }
        } catch {
            throw Failure.unreadable(error.localizedDescription)
        }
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
