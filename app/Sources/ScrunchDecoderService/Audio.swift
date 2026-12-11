import AVFoundation
import Foundation
import ScrunchDecoderProtocol
import ScrunchEngine

/// A WAV, AIFF or FLAC file (#139) opened in the decoder helper, the only place a sound is
/// decoded. The app process reads only the signature in the first 12 bytes
/// (`ImageType(signatureOf:)`), never the sound. Before AVFoundation reads it, the engine checks
/// that its chunks or metadata blocks are not cut short, and reads how many frames it holds and
/// the tags the policy keeps (`readAudio`). AVFoundation then decodes it, from a temporary file in
/// the helper's own container, to 32-bit float samples, one or two channels: a sound with more
/// channels is mixed down to two. Its calls block until AVFoundation answers, and AVFoundation's
/// reader waits on Swift's cooperative pool: call it from a dispatch queue, as the helper's
/// requests run, never from a task on that pool.
struct AudioInput {
    /// The tags and cover art the policy keeps.
    let tags: AudioTags
    let sampleRate: Int
    /// 1 or 2.
    let channels: Int
    /// How many frames the file says it holds, when it says (`AudioFile.frames`).
    private let frames: UInt64?
    private let file: TemporaryFile
    private let track: AVAssetTrack
    private let asset: AVURLAsset

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    init(_ data: Data, policy: ScrunchEngine.MetadataPolicy) throws {
        guard let type = ImageType(signatureOf: data), let fileExtension = Self.extensions[type] else {
            throw Failure(description: "not a WAV, AIFF or FLAC file")
        }
        let read = try readAudio(input: data, policy: policy)
        tags = read.tags
        frames = read.frames
        file = try TemporaryFile(data, fileExtension: fileExtension)
        asset = AVURLAsset(url: file.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        // The completion handler, not `async`: a request's thread waits for it, and an `async`
        // load would need a thread of Swift's cooperative pool, which such waits can use up.
        let loaded = Loaded<[AVAssetTrack]>()
        asset.loadTracks(withMediaType: .audio) { tracks, error in loaded.set(tracks, error) }
        guard let track = try loaded.wait().first else { throw Failure(description: "the file has no sound track") }
        self.track = track
        // The decoder's own output format, from its first buffer, gives the sample rate and the
        // number of channels.
        let probe = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
        guard probe.canAdd(output) else { throw Failure(description: "the sound cannot be decoded") }
        probe.add(output)
        defer { probe.cancelReading() }
        guard probe.startReading(), let first = output.copyNextSampleBuffer(),
              let description = CMSampleBufferGetFormatDescription(first),
              let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              format.mSampleRate >= 1, format.mSampleRate <= 768_000, format.mChannelsPerFrame >= 1
        else { throw Failure(description: "the sound's format cannot be read") }
        sampleRate = Int(format.mSampleRate)
        channels = min(Int(format.mChannelsPerFrame), 2)
    }

    private static let extensions: [ImageType: String] = [.wav: "wav", .aiff: "aiff", .flac: "flac"]

    /// The decoded samples, interleaved, in order, in the chunks AVFoundation hands out. Throws
    /// when AVFoundation cannot decode the sound to its end, or decodes another number of frames
    /// than the file says it holds: AVFoundation decodes a FLAC cut short in its frames without
    /// an error.
    func readSamples(_ body: ([Float]) throws -> Void) throws {
        try withReader { next in
            while let buffer = next() {
                try body(Self.floats(in: buffer))
            }
        }
    }

    /// Runs `body` with the next sample buffer of the sound as 32-bit float interleaved samples,
    /// nil at its end, then checks that the reader read it to its end and that it had as many
    /// frames as the file says.
    func withReader(_ body: (_ next: () -> CMSampleBuffer?) throws -> Void) throws {
        var decoded: UInt64 = 0
        let reader = try AVAssetReader(asset: asset)
        var settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false, AVNumberOfChannelsKey: channels,
        ]
        if channels == 2 {
            var layout = AudioChannelLayout()
            layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
            settings[AVChannelLayoutKey] = Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)
        }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure(description: "the sound cannot be decoded") }
        reader.add(output)
        guard reader.startReading() else {
            throw Self.decodeFailure(reader)
        }
        defer { reader.cancelReading() }
        try body {
            let buffer = output.copyNextSampleBuffer()
            if let buffer { decoded += UInt64(max(CMSampleBufferGetNumSamples(buffer), 0)) }
            return buffer
        }
        guard reader.status == .completed else {
            throw Self.decodeFailure(reader)
        }
        if let frames, decoded != frames {
            throw Failure(description: "the sound is cut short: \(decoded) of \(frames) frames")
        }
    }

    /// The failure of `reader`, with its error.
    private static func decodeFailure(_ reader: AVAssetReader) -> Failure {
        Failure(description: "the sound cannot be decoded: \(reader.error.map(String.init(describing:)) ?? "")")
    }

    private static func floats(in buffer: CMSampleBuffer) throws -> [Float] {
        guard let block = CMSampleBufferGetDataBuffer(buffer) else { return [] }
        let count = CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size
        var floats = [Float](repeating: 0, count: count)
        let status = floats.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: bytes.baseAddress!)
        }
        guard status == noErr else { throw Failure(description: "the sound cannot be decoded (\(status))") }
        return floats
    }
}

/// Sound files (#139): a WAV becomes an MP3 (LAME, VBR), an AIFF or a FLAC an AAC file in M4A
/// (AVFoundation). Tags and cover art come along as the policy allows; the cover art is shrunk
/// with the engine at the same preset.
enum Audio {
    /// The AAC bit rate for one or two channels: 256 kbps at Balanced, 160 kbps at Smallest, as
    /// a long-term average, so a quiet sound gets less. At a low sample rate the encoder takes
    /// less (`aacMaximumBitRate`).
    static func aacBitRate(_ quality: QualityPreset) -> Int? {
        switch quality {
        case .lossless: nil
        case .balanced: 256_000
        case .smallest: 160_000
        }
    }

    /// The highest AAC bit rate AVFoundation's encoder takes for `channels` at `sampleRate`, as
    /// the encoder reports it, nil when it reports none. At 44.1 and 48 kHz it is 256 kbps for
    /// one channel and 320 kbps for two, so the preset's rate fits; at 22.05 kHz it is 64 and
    /// 128 kbps, and a higher rate makes the writer fail.
    static func aacMaximumBitRate(channels: Int, sampleRate: Int) -> Int? {
        let count = UInt32(channels)
        var input = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 4 * count,
            mFramesPerPacket: 1, mBytesPerFrame: 4 * count, mChannelsPerFrame: count, mBitsPerChannel: 32,
            mReserved: 0
        )
        var output = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate), mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: 1024, mBytesPerFrame: 0, mChannelsPerFrame: count, mBitsPerChannel: 0, mReserved: 0
        )
        var converter: AudioConverterRef?
        guard AudioConverterNew(&input, &output, &converter) == noErr, let converter else { return nil }
        defer { AudioConverterDispose(converter) }
        var size: UInt32 = 0
        guard AudioConverterGetPropertyInfo(converter, kAudioConverterApplicableEncodeBitRates, &size, nil) == noErr
        else { return nil }
        var ranges = [AudioValueRange](repeating: AudioValueRange(), count: Int(size) / MemoryLayout<AudioValueRange>.size)
        guard AudioConverterGetProperty(converter, kAudioConverterApplicableEncodeBitRates, &size, &ranges) == noErr,
              let maximum = ranges.map(\.mMaximum).max(), maximum > 0
        else { return nil }
        return Int(maximum)
    }

    /// `data`, a WAV, AIFF or FLAC file, in `target` (MP3 or M4A) at `quality`, with the tags and
    /// cover art `policy` keeps. A sound is never encoded at Lossless.
    static func convert(
        _ data: Data, to target: ImageType, quality: QualityPreset, policy: ScrunchEngine.MetadataPolicy
    ) throws -> Data {
        guard quality != .lossless else { throw AudioInput.Failure(description: "a sound is not shrunk at Lossless") }
        let input = try AudioInput(data, policy: policy)
        var tags = input.tags
        tags.cover = tags.cover.map { shrunkCover($0, quality: quality, policy: policy) }
        switch target {
        case .mp3: return try mp3(input, tags: tags, quality: quality)
        case .m4a: return try aac(input, tags: tags, quality: quality)
        default: throw AudioInput.Failure(description: "\(target.rawValue) is not a sound output format")
        }
    }

    /// The cover art optimized by the engine at `quality`, or as it is when that is not smaller.
    static func shrunkCover(_ cover: Data, quality: QualityPreset, policy: ScrunchEngine.MetadataPolicy) -> Data {
        let options = OptimizeOptions(
            quality: quality.engineQuality, timeBudgetMs: nil, metadata: policy, pureRustPng: false,
            ownPngQuantizer: false, pureRustWebp: false, pureRustJpeg: false
        )
        guard let result = try? optimize(input: cover, options: options), result.report.changed,
              result.bytes.count < cover.count
        else { return cover }
        return result.bytes
    }

    private static func mp3(_ input: AudioInput, tags: AudioTags, quality: QualityPreset) throws -> Data {
        let encoder = try Mp3Encoder(
            channels: UInt8(input.channels), sampleRate: UInt32(input.sampleRate), quality: quality.engineQuality
        )
        try input.readSamples { try encoder.encode(samples: $0) }
        return try encoder.finish(tags: tags)
    }

    private static func aac(_ input: AudioInput, tags: AudioTags, quality: QualityPreset) throws -> Data {
        guard let presetRate = aacBitRate(quality) else { throw AudioInput.Failure(description: "no AAC at Lossless") }
        let sampleRate = min(input.sampleRate, 48000)
        // The encoder refuses a rate above its maximum for the channels and sample rate, such as
        // 256 kbps for one channel at 22.05 kHz: such a sound gets that maximum.
        let bitRate = aacMaximumBitRate(channels: input.channels, sampleRate: sampleRate).map { min(presetRate, $0) }
            ?? presetRate
        let output = try TemporaryFile(Data(), fileExtension: "m4a")
        try FileManager.default.removeItem(at: output.url)
        let writer = try AVAssetWriter(outputURL: output.url, fileType: .m4a)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: input.channels, AVEncoderBitRateKey: bitRate,
            AVEncoderBitRateStrategyKey: AVAudioBitRateStrategy_LongTermAverage,
        ]
        let encoder = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        encoder.expectsMediaDataInRealTime = false
        guard writer.canAdd(encoder) else { throw AudioInput.Failure(description: "AAC cannot be written") }
        writer.add(encoder)
        writer.metadata = metadata(tags)
        guard writer.startWriting() else {
            throw Audio.writeFailure(writer)
        }
        writer.startSession(atSourceTime: .zero)
        try input.withReader { next in
            while let buffer = next() {
                while !encoder.isReadyForMoreMediaData {
                    guard writer.status == .writing else { break }
                    usleep(1000)
                }
                guard encoder.append(buffer) else {
                    throw Audio.writeFailure(writer)
                }
            }
        }
        encoder.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else {
            throw Audio.writeFailure(writer)
        }
        return try Data(contentsOf: output.url)
    }

    /// The failure of `writer`, with its error.
    private static func writeFailure(_ writer: AVAssetWriter) -> AudioInput.Failure {
        AudioInput.Failure(description: "AAC cannot be written: \(writer.error.map(String.init(describing:)) ?? "")")
    }

    /// The iTunes metadata of an M4A with `tags`. The location goes in a free-form item named
    /// LOCATION, as iTunes has no item for it.
    static func metadata(_ tags: AudioTags) -> [AVMetadataItem] {
        func item(_ identifier: AVMetadataIdentifier, _ value: NSCopying & NSObjectProtocol, _ type: CFString) -> AVMetadataItem {
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.value = value
            item.dataType = type as String
            return item
        }
        var items: [AVMetadataItem] = []
        let texts: [(AVMetadataIdentifier, String?)] = [
            (.iTunesMetadataSongName, tags.title), (.iTunesMetadataArtist, tags.artist),
            (.iTunesMetadataAlbum, tags.album), (.iTunesMetadataReleaseDate, tags.date),
            (.iTunesMetadataUserGenre, tags.genre), (.iTunesMetadataUserComment, tags.comment),
            (AVMetadataIdentifier(rawValue: "itlk/com.apple.iTunes.LOCATION"), tags.location),
        ]
        for case let (identifier, text?) in texts {
            items.append(item(identifier, text as NSString, kCMMetadataBaseDataType_UTF8))
        }
        // "3" or "3/12": the track number and the count, 16 bits each, between two zero halves.
        if let track = tags.track {
            let parts = track.split(separator: "/").map { UInt16($0.trimmingCharacters(in: .whitespaces)) ?? 0 }
            if let number = parts.first, number > 0 {
                let count = parts.count > 1 ? parts[1] : 0
                let bytes: [UInt8] = [0, 0, UInt8(number >> 8), UInt8(number & 0xFF), UInt8(count >> 8), UInt8(count & 0xFF), 0, 0]
                items.append(item(.iTunesMetadataTrackNumber, Data(bytes) as NSData, kCMMetadataBaseDataType_RawData))
            }
        }
        if let cover = tags.cover {
            let type = cover.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? kCMMetadataBaseDataType_PNG : kCMMetadataBaseDataType_JPEG
            items.append(item(.iTunesMetadataCoverArt, cover as NSData, type))
        }
        return items
    }
}

/// A file in the helper's temporary folder, deleted when the last copy goes.
final class TemporaryFile: Sendable {
    let url: URL

    init(_ data: Data, fileExtension: String) throws {
        url = FileManager.default.temporaryDirectory
            .appending(path: "scrunch-\(UUID().uuidString).\(fileExtension)", directoryHint: .notDirectory)
        try data.write(to: url)
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

/// A value an AVFoundation completion handler hands to the request that waits for it.
private final class Loaded<Value>: @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0)
    private var result: Result<Value, any Error>?

    func set(_ value: Value?, _ error: (any Error)?) {
        result = value.map { .success($0) } ?? .failure(error ?? AudioInput.Failure(description: "nothing loaded"))
        done.signal()
    }

    /// The value, once `set` gave it; the semaphore orders the write before this read.
    func wait() throws -> Value {
        done.wait()
        return try result!.get()
    }
}
