import Foundation

/// What the app asks the helper to do with an MP4 or MOV file (#125): the file to read and the
/// file to write, as file handles, never their bytes. The app opens both, so the helper needs no
/// file access of its own and no new entitlement; XPC passes the handles as file descriptors.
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

    public init(input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset, metadata: MetadataPolicy) {
        self.input = input
        self.output = output
        self.type = type
        self.quality = quality
        self.metadata = metadata
    }

    public static var supportsSecureCoding: Bool { true }

    public func encode(with coder: NSCoder) {
        coder.encode(input, forKey: "input")
        coder.encode(output, forKey: "output")
        coder.encode(type.rawValue, forKey: "type")
        coder.encode(quality.rawValue, forKey: "quality")
        coder.encode(metadata.removeLocation, forKey: "removeLocation")
        coder.encode(metadata.keepOther, forKey: "keepOther")
    }

    public init?(coder: NSCoder) {
        guard let input = coder.decodeObject(of: FileHandle.self, forKey: "input"),
              let output = coder.decodeObject(of: FileHandle.self, forKey: "output"),
              let type = (coder.decodeObject(of: NSString.self, forKey: "type") as String?).flatMap(ImageType.init),
              type.isVideo,
              let quality = (coder.decodeObject(of: NSString.self, forKey: "quality") as String?).flatMap(QualityPreset.init)
        else { return nil }
        self.input = input
        self.output = output
        self.type = type
        self.quality = quality
        metadata = MetadataPolicy(
            removeLocation: coder.decodeBool(forKey: "removeLocation"), keepOther: coder.decodeBool(forKey: "keepOther")
        )
    }
}

/// What the app asks the helper to do for Convert to GIF (#126): the video to read and the empty
/// file to write the GIF into, as file handles, never their bytes, as for `VideoRequest`.
@objc(SCGIFRequest)
public final class GIFRequest: NSObject, NSSecureCoding, Sendable {
    /// The video, open for reading.
    public let input: FileHandle
    /// An empty file, open for writing: the helper writes the GIF here, or nothing.
    public let output: FileHandle
    /// The video's container, `.mp4` or `.mov`.
    public let type: ImageType
    public let quality: QualityPreset
    /// Names the request for `cancelOptimize`, which ends it; a new one for each request.
    public let id: UUID

    public init(input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset, id: UUID = UUID()) {
        self.input = input
        self.output = output
        self.type = type
        self.quality = quality
        self.id = id
    }

    public static var supportsSecureCoding: Bool { true }

    public func encode(with coder: NSCoder) {
        coder.encode(input, forKey: "input")
        coder.encode(output, forKey: "output")
        coder.encode(type.rawValue, forKey: "type")
        coder.encode(quality.rawValue, forKey: "quality")
        coder.encode(id as NSUUID, forKey: "id")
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

    public init(input: FileHandle, output: FileHandle, type: ImageType, metadata: MetadataPolicy) {
        self.input = input
        self.output = output
        self.type = type
        self.metadata = metadata
    }

    public static var supportsSecureCoding: Bool { true }

    public func encode(with coder: NSCoder) {
        coder.encode(input, forKey: "input")
        coder.encode(output, forKey: "output")
        coder.encode(type.rawValue, forKey: "type")
        coder.encode(metadata.removeLocation, forKey: "removeLocation")
        coder.encode(metadata.keepOther, forKey: "keepOther")
    }

    public init?(coder: NSCoder) {
        guard let input = coder.decodeObject(of: FileHandle.self, forKey: "input"),
              let output = coder.decodeObject(of: FileHandle.self, forKey: "output"),
              let type = (coder.decodeObject(of: NSString.self, forKey: "type") as String?).flatMap(ImageType.init),
              type.isVideo
        else { return nil }
        self.input = input
        self.output = output
        self.type = type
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
    /// The video track's width and height, as stored (before its preferred transform, if any).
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
/// (#126): how long it plays, in seconds, and whether it is HDR; and for Remove audio's (#127),
/// whether it has an audio track.
public struct VideoFacts: Equatable, Sendable {
    public var duration: Double
    public var isHDR: Bool
    public var hasAudio: Bool

    public init(duration: Double, isHDR: Bool, hasAudio: Bool = false) {
        self.duration = duration
        self.isHDR = isHDR
        self.hasAudio = hasAudio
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
        case let .shrunk(result): VideoFacts(duration: result.duration, isHDR: result.isHDR, hasAudio: result.hasAudio)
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
                    hasAudio: coder.decodeBool(forKey: "hasAudio")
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
