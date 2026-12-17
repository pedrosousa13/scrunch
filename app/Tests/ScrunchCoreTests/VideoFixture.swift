import AVFoundation
import CoreGraphics
import Foundation

/// Short videos for the video tests (#125), written in code with AVAssetWriter so no large
/// binary fixture is checked in. Each frame is a moving gradient with moving shapes and a fixed
/// grain, so the encoders have edges, flat areas and texture to work on.
enum VideoFixture {
    struct Options {
        var fileType: AVFileType = .mov
        var codec: AVVideoCodecType = .h264
        var width = 1920
        var height = 1080
        var frames = 30
        var framesPerSecond: Int32 = 30
        /// The H.264 or HEVC bit rate, in bits per second.
        var bitRate = 30_000_000
        /// A 440 Hz tone as an AAC track.
        var audio = true
        var metadata: [AVMetadataItem] = []
        /// Picks the drawing, so calibration clips differ.
        var scene = 0
        /// How strong the fixed grain is, from 0 (none) to 1.
        var grain = 0.08
        /// The video track's preferred transform: a quarter turn for a phone held upright.
        var transform = CGAffineTransform.identity
    }

    /// Writes the video under `HardwareEncoderLock` (#306), which a test with the
    /// `.hardwareEncoder` trait already holds, so no HEIC or other video encodes at the same time.
    static func write(to url: URL, _ options: Options = Options()) async throws {
        try await HardwareEncoderLock.exclusively { try await encode(to: url, options) }
    }

    private static func encode(to url: URL, _ options: Options) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: options.fileType)
        writer.metadata = options.metadata
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: options.codec, AVVideoWidthKey: options.width, AVVideoHeightKey: options.height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: options.bitRate],
        ])
        video.expectsMediaDataInRealTime = false
        video.transform = options.transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: options.width, kCVPixelBufferHeightKey as String: options.height,
        ])
        writer.add(video)
        var audio: AVAssetWriterInput?
        if options.audio {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 64_000,
            ])
            input.expectsMediaDataInRealTime = false
            writer.add(input)
            audio = input
        }
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        let grain = Self.grain(width: options.width, height: options.height)
        let samplesPerFrame = Int(sampleRate) / Int(options.framesPerSecond)
        // Each input is fed as soon as it is ready, not in turn: the writer interleaves the
        // tracks, so it can hold one input until the other has given more. Waiting for one input
        // while the other is starved left the writer and this loop waiting on each other forever
        // (#126). Each input is marked finished after its last sample, so the other is not held.
        var (frame, audioFrame) = (0, options.audio ? 0 : options.frames)
        var lastProgress = ContinuousClock.now
        while frame < options.frames || audioFrame < options.frames {
            if writer.status == .failed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
            var progressed = false
            if frame < options.frames, video.isReadyForMoreMediaData {
                guard let pool = adaptor.pixelBufferPool else { throw CocoaError(.fileWriteUnknown) }
                var buffer: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
                guard let buffer else { throw CocoaError(.fileWriteUnknown) }
                draw(frame, scene: options.scene, grain: grain, strength: options.grain, into: buffer)
                let time = CMTime(value: Int64(frame), timescale: options.framesPerSecond)
                guard adaptor.append(buffer, withPresentationTime: time) else {
                    throw writer.error ?? CocoaError(.fileWriteUnknown)
                }
                frame += 1
                if frame == options.frames { video.markAsFinished() }
                progressed = true
            }
            if let audio, audioFrame < options.frames, audio.isReadyForMoreMediaData {
                guard audio.append(try tone(from: audioFrame * samplesPerFrame, count: samplesPerFrame)) else {
                    throw writer.error ?? CocoaError(.fileWriteUnknown)
                }
                audioFrame += 1
                if audioFrame == options.frames { audio.markAsFinished() }
                progressed = true
            }
            if progressed {
                lastProgress = .now
            } else {
                // A safety net, not a budget: a writer that takes nothing for this long is stuck,
                // and the test fails instead of hanging the whole run.
                if ContinuousClock.now - lastProgress > stallLimit {
                    throw Stalled(videoFrames: frame, audioFrames: audioFrame, of: options.frames)
                }
                try await Task.sleep(for: .milliseconds(2))
            }
        }
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    /// A QuickTime location (ISO 6709, in the metadata and user data atoms) and a title.
    static func locationAndTitle(title: String = "Scrunch fixture title") -> [AVMetadataItem] {
        func item(_ identifier: AVMetadataIdentifier, _ value: String) -> AVMetadataItem {
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.value = value as NSString
            item.dataType = kCMMetadataBaseDataType_UTF8 as String
            return item
        }
        return [
            item(.quickTimeMetadataLocationISO6709, location),
            item(.quickTimeUserDataLocationISO6709, location),
            item(.quickTimeMetadataTitle, title),
        ]
    }

    /// The fixture's location, as written in its metadata.
    static let location = "+48.8584+002.2945+035.000/"

    private static let sampleRate: Double = 44_100

    /// How long the writer may take no sample before `write` gives up.
    private static let stallLimit: Duration = .seconds(60)

    /// The writer took no sample for `stallLimit`.
    struct Stalled: Error, CustomStringConvertible {
        let videoFrames: Int
        let audioFrames: Int
        let of: Int

        var description: String {
            "the fixture's writer took no sample for \(stallLimit): \(videoFrames) of \(of) video frames "
                + "and \(audioFrames) of \(of) audio frames written"
        }
    }

    /// Fixed noise, the same in every frame, as a sensor's grain would be in a still shot.
    private static func grain(width: Int, height: Int) -> CGImage? {
        var state: UInt32 = 0x9E37_79B9
        var bytes = [UInt8](repeating: 0, count: width * height)
        for index in bytes.indices {
            state ^= state << 13
            state ^= state >> 17
            state ^= state << 5
            bytes[index] = UInt8(truncatingIfNeeded: state)
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent
        )
    }

    private static func draw(_ frame: Int, scene: Int, grain: CGImage?, strength: Double, into buffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let (width, height) = (CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer))
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return }
        let (w, h) = (CGFloat(width), CGFloat(height))
        let shift = CGFloat(frame) * w / 120
        let hue = CGFloat(scene) * 0.27
        let colors = [
            CGColor(red: 0.2 + hue.truncatingRemainder(dividingBy: 0.6), green: 0.35, blue: 0.6, alpha: 1),
            CGColor(red: 0.9, green: 0.7 - hue.truncatingRemainder(dividingBy: 0.4), blue: 0.3, alpha: 1),
        ] as CFArray
        let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: [0, 1])!
        context.drawLinearGradient(gradient, start: CGPoint(x: -shift, y: 0), end: CGPoint(x: w - shift, y: h), options: [
            .drawsBeforeStartLocation, .drawsAfterEndLocation,
        ])
        for index in 0..<(12 + 6 * scene) {
            let phase = CGFloat(index) * 0.7 + CGFloat(scene)
            let x = (CGFloat(index) * w / 9 + shift * (1 + phase.truncatingRemainder(dividingBy: 1))).truncatingRemainder(dividingBy: w)
            let y = h / 2 + sin(phase + CGFloat(frame) / 10) * h / 3
            context.setFillColor(CGColor(red: phase.truncatingRemainder(dividingBy: 1), green: 0.2, blue: 0.8, alpha: 0.9))
            let size = w / CGFloat(14 + index % 5)
            if index.isMultiple(of: 2) {
                context.fillEllipse(in: CGRect(x: x, y: y, width: size, height: size))
            } else {
                context.fill(CGRect(x: x, y: h - y, width: size, height: size / 3))
            }
        }
        // Thin lines, as text and edges in real footage.
        context.setStrokeColor(CGColor(gray: 0.05, alpha: 1))
        context.setLineWidth(2)
        for line in stride(from: 0, to: h, by: h / 24) {
            context.move(to: CGPoint(x: w / 10, y: line))
            context.addLine(to: CGPoint(x: w / 3, y: line + CGFloat(frame)))
        }
        context.strokePath()
        if let grain, strength > 0 {
            context.setAlpha(strength)
            context.setBlendMode(.overlay)
            context.draw(grain, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
    }

    /// `count` samples of a 440 Hz tone from sample `start`, 16-bit mono PCM.
    private static func tone(from start: Int, count: Int) throws -> CMSampleBuffer {
        var samples = (0..<count).map { index in
            Int16(sin(Double(start + index) * 2 * .pi * 440 / sampleRate) * 8_000)
        }
        var description = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked, mBytesPerPacket: 2,
            mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0
        )
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: nil, asbd: &description, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
            extensions: nil, formatDescriptionOut: &format
        )
        let length = count * 2
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: length, blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        )
        guard let block, let format else { throw CocoaError(.fileWriteUnknown) }
        samples.withUnsafeMutableBytes { bytes in
            _ = CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: length)
        }
        var buffer: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: count,
            presentationTimeStamp: CMTime(value: Int64(start), timescale: CMTimeScale(sampleRate)),
            packetDescriptions: nil, sampleBufferOut: &buffer
        )
        guard let buffer else { throw CocoaError(.fileWriteUnknown) }
        return buffer
    }

    /// Every sample's bytes of the tracks of `type`, in order, read without decoding.
    static func sampleData(of url: URL, _ type: AVMediaType) async throws -> Data {
        let asset = AVURLAsset(url: url)
        let reader = try AVAssetReader(asset: asset)
        let outputs = try await asset.loadTracks(withMediaType: type).map { AVAssetReaderTrackOutput(track: $0, outputSettings: nil) }
        outputs.forEach(reader.add)
        reader.startReading()
        var data = Data()
        for output in outputs {
            while let buffer = output.copyNextSampleBuffer() {
                guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
                var bytes = Data(count: CMBlockBufferGetDataLength(block))
                bytes.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
                data += bytes
            }
        }
        return data
    }
}
