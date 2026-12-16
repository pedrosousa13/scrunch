import Foundation

/// What the app asks the helper to do with an MP4 or MOV file (#125): the file to read and the
/// file to write, as file handles, never their bytes. The app opens both, so the helper needs no
/// file access of its own and no new entitlement; XPC passes the handles as file descriptors.
/// With a `size`, the capsule's minus button or Crop (#129): the video is encoded again at that
/// size, cropped to `crop` first when given, and always written.
@objc(SCVideoRequest)
public final class VideoRequest: NSObject, NSSecureCoding, Sendable {
    /// The video, open for reading.
    public let input: FileHandle
    /// An empty file, open for writing: the helper writes the shrunk video here, or nothing.
    public let output: FileHandle
    /// The container, `.mp4` or `.mov`, which the result keeps.
    public let type: ImageType
    public let quality: QualityPreset
    public let metadata: MetadataPolicy
    /// The size to encode the video at, as it shows, with even sides (#129); nil to shrink it at
    /// its own size.
    public let size: PixelSize?
    /// The part of the video to keep, as it shows (#129); nil for all of it. Only with `size`.
    public let crop: PixelRect?
    /// Names the request for `cancelOptimize`, which ends a shrink or a resize (#129, #133); a
    /// new one for each request.
    public let id: UUID

    public init(
        input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset, metadata: MetadataPolicy,
        size: PixelSize? = nil, crop: PixelRect? = nil, id: UUID = UUID()
    ) {
        self.input = input
        self.output = output
        self.type = type
        self.quality = quality
        self.metadata = metadata
        self.size = size
        self.crop = size == nil ? nil : crop
        self.id = id
    }

    public static var supportsSecureCoding: Bool { true }

    public func encode(with coder: NSCoder) {
        coder.encode(input, forKey: "input")
        coder.encode(output, forKey: "output")
        coder.encode(type.rawValue, forKey: "type")
        coder.encode(quality.rawValue, forKey: "quality")
        coder.encode(metadata.removeLocation, forKey: "removeLocation")
        coder.encode(metadata.keepOther, forKey: "keepOther")
        coder.encode(id as NSUUID, forKey: "id")
        if let size {
            coder.encode(size.width, forKey: "width")
            coder.encode(size.height, forKey: "height")
        }
        if let crop {
            coder.encode(true, forKey: "crops")
            coder.encode(crop.x, forKey: "cropX")
            coder.encode(crop.y, forKey: "cropY")
            coder.encode(crop.width, forKey: "cropWidth")
            coder.encode(crop.height, forKey: "cropHeight")
        }
    }

    public init?(coder: NSCoder) {
        guard let input = coder.decodeObject(of: FileHandle.self, forKey: "input"),
              let output = coder.decodeObject(of: FileHandle.self, forKey: "output"),
              let type = (coder.decodeObject(of: NSString.self, forKey: "type") as String?).flatMap(ImageType.init),
              type.isVideo,
              let quality = (coder.decodeObject(of: NSString.self, forKey: "quality") as String?).flatMap(QualityPreset.init),
              let id = coder.decodeObject(of: NSUUID.self, forKey: "id")
        else { return nil }
        self.input = input
        self.output = output
        self.type = type
        self.quality = quality
        self.id = id as UUID
        metadata = MetadataPolicy(
            removeLocation: coder.decodeBool(forKey: "removeLocation"), keepOther: coder.decodeBool(forKey: "keepOther")
        )
        let (width, height) = (coder.decodeInteger(forKey: "width"), coder.decodeInteger(forKey: "height"))
        size = width > 0 && height > 0 ? PixelSize(width: width, height: height) : nil
        crop = size != nil && coder.decodeBool(forKey: "crops") ? PixelRect(
            x: coder.decodeInteger(forKey: "cropX"), y: coder.decodeInteger(forKey: "cropY"),
            width: coder.decodeInteger(forKey: "cropWidth"), height: coder.decodeInteger(forKey: "cropHeight")
        ) : nil
    }
}

/// What the app asks the helper to do for Convert to GIF (#126), and for Convert to WebM (#130):
/// the video to read and the empty file to write the GIF or the WebM into, as file handles, never
/// their bytes, as for `VideoRequest`.
@objc(SCVideoConvertRequest)
public final class VideoConvertRequest: NSObject, NSSecureCoding, Sendable {
    /// The video, open for reading.
    public let input: FileHandle
    /// An empty file, open for writing: the helper writes the GIF or the WebM here, or nothing.
    public let output: FileHandle
    /// The video's container, `.mp4` or `.mov`.
    public let type: ImageType
    public let quality: QualityPreset
    /// Names the request for `cancelOptimize`, which ends it; a new one for each request.
    public let id: UUID
    /// How long the app waits for the reply: `DecoderHelper.videoTimeout`, or for a WebM, the
    /// longer `DecoderHelper.webmTimeout(for:)`.
    public let timeout: Duration

    public init(
        input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset, id: UUID = UUID(),
        timeout: Duration = DecoderHelper.videoTimeout
    ) {
        self.input = input
        self.output = output
        self.type = type
        self.quality = quality
        self.id = id
        self.timeout = timeout
    }

    /// How long the helper lets the request run before it exits: a second past `timeout`, so the
    /// app reports the timeout first.
    public var watchdog: Duration { timeout + .seconds(1) }

    public static var supportsSecureCoding: Bool { true }

    public func encode(with coder: NSCoder) {
        coder.encode(input, forKey: "input")
        coder.encode(output, forKey: "output")
        coder.encode(type.rawValue, forKey: "type")
        coder.encode(quality.rawValue, forKey: "quality")
        coder.encode(id as NSUUID, forKey: "id")
        coder.encode(Int64(timeout.components.seconds), forKey: "timeout")
    }

    public init?(coder: NSCoder) {
        guard let input = coder.decodeObject(of: FileHandle.self, forKey: "input"),
              let output = coder.decodeObject(of: FileHandle.self, forKey: "output"),
              let type = (coder.decodeObject(of: NSString.self, forKey: "type") as String?).flatMap(ImageType.init),
              type.isVideo,
              let quality = (coder.decodeObject(of: NSString.self, forKey: "quality") as String?).flatMap(QualityPreset.init),
              let id = coder.decodeObject(of: NSUUID.self, forKey: "id")
        else { return nil }
        self.input = input
        self.output = output
        self.type = type
        self.quality = quality
        self.id = id as UUID
        let seconds = coder.decodeInt64(forKey: "timeout")
        timeout = seconds > 0 ? .seconds(seconds) : DecoderHelper.videoTimeout
    }
}

/// What the app asks the helper to do for Remove audio (#127): the video to read and the empty
/// file to write it into again without its audio tracks, as file handles, never their bytes, as
/// for `VideoRequest`. The new file keeps the metadata `metadata` keeps.
@objc(SCAudioRemovalRequest)
public final class AudioRemovalRequest: NSObject, NSSecureCoding, Sendable {
    /// The video, open for reading.
    public let input: FileHandle
    /// An empty file, open for writing: the helper writes the video here, or nothing.
    public let output: FileHandle
    /// The container, `.mp4` or `.mov`, which the new file keeps.
    public let type: ImageType
    public let metadata: MetadataPolicy
    /// Names the request for `cancelOptimize`, which ends it (#133); a new one for each request.
    public let id: UUID

    public init(input: FileHandle, output: FileHandle, type: ImageType, metadata: MetadataPolicy, id: UUID = UUID()) {
        self.input = input
        self.output = output
        self.type = type
        self.metadata = metadata
        self.id = id
    }

    public static var supportsSecureCoding: Bool { true }

    public func encode(with coder: NSCoder) {
        coder.encode(input, forKey: "input")
        coder.encode(output, forKey: "output")
        coder.encode(type.rawValue, forKey: "type")
        coder.encode(metadata.removeLocation, forKey: "removeLocation")
        coder.encode(metadata.keepOther, forKey: "keepOther")
        coder.encode(id as NSUUID, forKey: "id")
    }

    public init?(coder: NSCoder) {
        guard let input = coder.decodeObject(of: FileHandle.self, forKey: "input"),
              let output = coder.decodeObject(of: FileHandle.self, forKey: "output"),
              let type = (coder.decodeObject(of: NSString.self, forKey: "type") as String?).flatMap(ImageType.init),
              type.isVideo,
              let id = coder.decodeObject(of: NSUUID.self, forKey: "id")
        else { return nil }
        self.input = input
        self.output = output
        self.type = type
        self.id = id as UUID
        metadata = MetadataPolicy(
            removeLocation: coder.decodeBool(forKey: "removeLocation"), keepOther: coder.decodeBool(forKey: "keepOther")
        )
    }
}

/// A shrunk video (#125), as the helper wrote it: what later video work (#126, #127, #129, #130,
/// #132, #133) builds on.
public struct VideoResult: Equatable, Sendable {
    /// The size of the file written, in bytes.
    public var size: Int
    /// The video track's codec as its four-character code: "hvc1" (HEVC) or "avc1" (H.264)
    /// when it was encoded again, the original's at Lossless, which copies the samples.
    public var codec: String
    /// The SSIMULACRA2 score of each sampled frame against the same frame of the original, in
    /// time order; empty at Lossless, which copies the samples.
    public var scores: [Double]
    /// How long the video plays, in seconds.
    public var duration: Double
    /// The video track's width and height as the picture shows, after its preferred transform.
    public var width: Int
    public var height: Int
    /// Whether the video has an audio track; it is copied as it is.
    public var hasAudio: Bool
    /// Whether the video is HDR (a PQ or HLG transfer): only at Lossless, which copies the
    /// samples (#126).
    public var isHDR: Bool

    public init(
        size: Int, codec: String, scores: [Double], duration: Double, width: Int, height: Int, hasAudio: Bool,
        isHDR: Bool = false
    ) {
        self.size = size
        self.codec = codec
        self.scores = scores
        self.duration = duration
        self.width = width
        self.height = height
        self.hasAudio = hasAudio
        self.isHDR = isHDR
    }
}

/// What the helper read of a video it shrank or left as it is, for Convert to GIF's offer
/// (#126): how long it plays, in seconds, and whether it is HDR; for Remove audio's (#127),
/// whether it has an audio track; and for the minus button's and Crop's (#129), its width and
/// height as the picture shows, 0 when not known.
public struct VideoFacts: Equatable, Sendable {
    public var duration: Double
    public var isHDR: Bool
    public var hasAudio: Bool
    public var width: Int
    public var height: Int

    public init(duration: Double, isHDR: Bool, hasAudio: Bool = false, width: Int = 0, height: Int = 0) {
        self.duration = duration
        self.isHDR = isHDR
        self.hasAudio = hasAudio
        self.width = width
        self.height = height
    }
}

/// What shrinking a video gave.
public enum VideoOutcome: Equatable, Sendable {
    /// A smaller video was written to the output.
    case shrunk(VideoResult)
    /// Nothing was written; the video stays as it is. `facts` are the original's.
    case unchanged(UnchangedReason, VideoFacts)

    /// The facts of the video the user now has: the shrunk one, or the original left as it is.
    public var facts: VideoFacts {
        switch self {
        case let .shrunk(result):
            VideoFacts(
                duration: result.duration, isHDR: result.isHDR, hasAudio: result.hasAudio, width: result.width,
                height: result.height
            )
        case let .unchanged(_, facts): facts
        }
    }
}

/// A `VideoOutcome` over XPC.
@objc(SCVideoReply)
public final class VideoReply: NSObject, NSSecureCoding, Sendable {
    public let outcome: VideoOutcome

    public init(_ outcome: VideoOutcome) {
        self.outcome = outcome
    }

    public static var supportsSecureCoding: Bool { true }

    public func encode(with coder: NSCoder) {
        switch outcome {
        case let .unchanged(reason, facts):
            coder.encode(reason.rawValue, forKey: "unchanged")
            coder.encode(facts.duration, forKey: "duration")
            coder.encode(facts.isHDR, forKey: "isHDR")
            coder.encode(facts.hasAudio, forKey: "hasAudio")
            coder.encode(facts.width, forKey: "width")
            coder.encode(facts.height, forKey: "height")
        case let .shrunk(result):
            coder.encode(result.size, forKey: "size")
            coder.encode(result.codec, forKey: "codec")
            coder.encode(result.scores.map(NSNumber.init(value:)), forKey: "scores")
            coder.encode(result.duration, forKey: "duration")
            coder.encode(result.width, forKey: "width")
            coder.encode(result.height, forKey: "height")
            coder.encode(result.hasAudio, forKey: "hasAudio")
            coder.encode(result.isHDR, forKey: "isHDR")
        }
    }

    public init?(coder: NSCoder) {
        if let reason = coder.decodeObject(of: NSString.self, forKey: "unchanged") {
            guard let reason = UnchangedReason(rawValue: reason as String) else { return nil }
            outcome = .unchanged(
                reason, VideoFacts(
                    duration: coder.decodeDouble(forKey: "duration"), isHDR: coder.decodeBool(forKey: "isHDR"),
                    hasAudio: coder.decodeBool(forKey: "hasAudio"), width: coder.decodeInteger(forKey: "width"),
                    height: coder.decodeInteger(forKey: "height")
                )
            )
            return
        }
        guard let codec = coder.decodeObject(of: NSString.self, forKey: "codec"),
              let scores = coder.decodeArrayOfObjects(ofClass: NSNumber.self, forKey: "scores")
        else { return nil }
        outcome = .shrunk(VideoResult(
            size: coder.decodeInteger(forKey: "size"), codec: codec as String, scores: scores.map(\.doubleValue),
            duration: coder.decodeDouble(forKey: "duration"), width: coder.decodeInteger(forKey: "width"),
            height: coder.decodeInteger(forKey: "height"), hasAudio: coder.decodeBool(forKey: "hasAudio"),
            isHDR: coder.decodeBool(forKey: "isHDR")
        ))
    }
}
