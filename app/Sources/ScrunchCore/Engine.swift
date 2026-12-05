import Foundation
import ScrunchDecoderProtocol

/// How small the user wants images; see `ScrunchDecoderProtocol.QualityPreset`.
public typealias QualityPreset = ScrunchDecoderProtocol.QualityPreset
/// Why an image was left as it was; see `ScrunchDecoderProtocol.UnchangedReason`.
public typealias UnchangedReason = ScrunchDecoderProtocol.UnchangedReason
/// What images keep of their metadata; see `ScrunchDecoderProtocol.MetadataPolicy`.
public typealias MetadataPolicy = ScrunchDecoderProtocol.MetadataPolicy

/// What optimizing one image gave.
public enum OptimizeOutcome: Equatable, Sendable {
    /// A changed image in the same format, never larger: smaller, or the same size when only
    /// metadata was blanked where it was. `transparent` when the image has a pixel that is not
    /// fully opaque, so it cannot become a JPEG; never for a JPEG. The engine reads it from the
    /// pixels it decodes anyway, so the app needs no decode of its own.
    case changed(Data, transparent: Bool)
    /// An HDR JPEG with the metadata the policy removes blanked where it was, every other byte
    /// as it was. An HDR JPEG with nothing to remove comes back as `unchanged(.hdr)`.
    case hdrMetadataRemoved(Data)
    /// A smaller HDR JPEG that is still HDR: its primary image and gain map re-encoded and put
    /// back together with their gain map settings (#171).
    case hdrShrunk(Data)
    /// An HDR JPEG whose metadata, blanked where it was, took what makes it HDR with it: a gain
    /// map that could not be read, or gain map settings that had to be blanked. The same size,
    /// shown as SDR.
    case hdrFlattened(Data)
    /// The image stays as it is.
    case unchanged(UnchangedReason)
}

/// Decoded pixels: 8-bit RGBA, unpremultiplied, rows top to bottom with no padding.
public struct DecodedImage: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let rgba: Data

    public init(width: Int, height: Int, rgba: Data) {
        self.width = width
        self.height = height
        self.rgba = rgba
    }

    /// Whether `rgba` holds exactly width × height pixels, so the pixels can be read safely.
    public var isValid: Bool {
        guard width > 0, height > 0 else { return false }
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        let (bytes, overflowAgain) = pixels.multipliedReportingOverflow(by: 4)
        return !overflow && !overflowAgain && rgba.count == bytes
    }
}

public enum EngineFailure: Error, Equatable, Sendable {
    /// The engine rejected the input: malformed, unsupported or too large.
    case rejected(String)
    /// The helper did not reply within the per-request timeout.
    case timedOut
    /// The helper crashed or its connection failed.
    case helperFailed(String)
    /// The calling task was cancelled; the request was abandoned.
    case cancelled

    public var reason: String {
        switch self {
        case let .rejected(message): return message
        case .timedOut: return "the decoder took too long"
        case let .helperFailed(message): return "the decoder stopped: \(message)"
        case .cancelled: return "cancelled"
        }
    }
}

/// The image engine as the app sees it. The app's implementation is `XPCEngine`, so untrusted
/// bytes are only ever parsed in the sandboxed decoder helper, never in the app process.
public protocol Engine: Sendable {
    /// Shrinks a PNG or JPEG as far as `quality` allows within `budget`, keeping its format and
    /// the metadata `metadata` keeps.
    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration
    ) async throws(EngineFailure) -> OptimizeOutcome
    /// The first tier (#28): a fast, lossless result, whatever the preset, with no quality search.
    /// A JPEG only loses the metadata `metadata` removes.
    func optimizeFast(_ image: Data, metadata: MetadataPolicy) async throws(EngineFailure) -> OptimizeOutcome
    /// The smallest image in `format` that meets `quality`, converted from the other format when
    /// needed, with the metadata `metadata` keeps. Unlike `optimize`, the result may be larger
    /// than the input.
    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy
    ) async throws(EngineFailure) -> Data
    /// Decodes the first frame of an image to RGBA8.
    func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage
}

extension Engine {
    /// With the whole budget, `DecoderHelper.optimizerBudget`.
    public func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy
    ) async throws(EngineFailure) -> OptimizeOutcome {
        try await optimize(image, quality: quality, metadata: metadata, budget: DecoderHelper.optimizerBudget)
    }
}

extension Engine {
    /// `optimize`, with "Shrink HDR images" (#171). Off, a smaller HDR result is not used: the
    /// request gives what the final tier gave before #171, the fast tier's blanking in place.
    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration, shrinkHDR: Bool
    ) async throws(EngineFailure) -> OptimizeOutcome {
        let outcome = try await optimize(image, quality: quality, metadata: metadata, budget: budget)
        guard !shrinkHDR, case .hdrShrunk = outcome else { return outcome }
        return try await optimizeFast(image, metadata: metadata)
    }
}
