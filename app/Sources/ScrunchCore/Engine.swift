import Foundation
import ScrunchDecoderProtocol

/// How small the user wants images; see `ScrunchDecoderProtocol.QualityPreset`.
public typealias QualityPreset = ScrunchDecoderProtocol.QualityPreset
/// Why an image was left as it was; see `ScrunchDecoderProtocol.UnchangedReason`.
public typealias UnchangedReason = ScrunchDecoderProtocol.UnchangedReason
/// What images keep of their metadata; see `ScrunchDecoderProtocol.MetadataPolicy`.
public typealias MetadataPolicy = ScrunchDecoderProtocol.MetadataPolicy
/// What shrinking a video gave (#125); see `ScrunchDecoderProtocol.VideoOutcome`.
public typealias VideoOutcome = ScrunchDecoderProtocol.VideoOutcome
/// A shrunk video (#125); see `ScrunchDecoderProtocol.VideoResult`.
public typealias VideoResult = ScrunchDecoderProtocol.VideoResult
/// What the helper read of a video (#126); see `ScrunchDecoderProtocol.VideoFacts`.
public typealias VideoFacts = ScrunchDecoderProtocol.VideoFacts
/// A size in pixels; see `ScrunchDecoderProtocol.PixelSize`.
public typealias PixelSize = ScrunchDecoderProtocol.PixelSize
/// A rectangle in pixels (#118); see `ScrunchDecoderProtocol.PixelRect`.
public typealias PixelRect = ScrunchDecoderProtocol.PixelRect
/// What shrinking a PDF gave (#134); see `ScrunchDecoderProtocol.PDFOutcome`.
public typealias PDFOutcome = ScrunchDecoderProtocol.PDFOutcome
/// What Fit under gave for a PDF (#136); see `ScrunchDecoderProtocol.PDFFitOutcome`.
public typealias PDFFitOutcome = ScrunchDecoderProtocol.PDFFitOutcome

/// What optimizing one image gave.
public enum OptimizeOutcome: Equatable, Sendable {
    /// A changed image in the same format, never larger: smaller, or the same size when only
    /// metadata was blanked where it was. `transparent` when the image has a pixel that is not
    /// fully opaque, so it cannot become a JPEG; never for a JPEG. The engine reads it from the
    /// pixels it decodes anyway, so the app needs no decode of its own. `score` is the engine's
    /// SSIMULACRA2 score of the image against the original, 100 when the pixels are the same
    /// (#153); nil when the engine did not score it: a HEIC, WebP, AVIF or TIFF.
    case changed(Data, transparent: Bool, score: Double? = nil)
    /// An HDR JPEG with the metadata the policy removes blanked where it was, every other byte
    /// as it was. An HDR JPEG with nothing to remove comes back as `unchanged(.hdr)`.
    case hdrMetadataRemoved(Data)
    /// A smaller HDR JPEG that is still HDR: its primary image and gain map re-encoded and put
    /// back together with their gain map settings (#171). `score` is the engine's SSIMULACRA2
    /// score of the primary image against the original's (#153), as for `changed`.
    case hdrShrunk(Data, score: Double? = nil)
    /// An HDR JPEG whose metadata, blanked where it was, took what makes it HDR with it: a gain
    /// map that could not be read, or gain map settings that had to be blanked. The same size,
    /// shown as SDR.
    case hdrFlattened(Data)
    /// The image stays as it is.
    case unchanged(UnchangedReason)
}

/// What a Fit under request (#121) gave.
public enum FitOutcome: Equatable, Sendable {
    /// The image in the same format at or under the limit; `downscaled` when it took a smaller
    /// size, because the lowest quality was still too large.
    case fitted(Data, downscaled: Bool)
    /// The image is already at or under the limit, and the preset finds nothing smaller; it
    /// stays as it is.
    case underLimit
    /// Nothing fits under the limit; the image stays as it is.
    case doesNotFit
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
    /// A conversion the helper did not make, so the image stays as it is: an HDR or animated
    /// HEIC (#161) or AVIF (#163), an animated WebP (#162), or an HDR or multi-page TIFF (#164),
    /// which another format would flatten or cut to one frame or page.
    case unchanged(UnchangedReason)

    public var reason: String {
        switch self {
        case let .rejected(message): return message
        case .timedOut: return "the decoder took too long"
        case let .helperFailed(message): return "the decoder stopped: \(message)"
        case .cancelled: return "cancelled"
        case let .unchanged(reason): return "left as it is: \(reason.rawValue)"
        }
    }
}

/// The image engine as the app sees it. The app's implementation is `XPCEngine`, so untrusted
/// bytes are only ever parsed in the sandboxed decoder helper, never in the app process.
public protocol Engine: Sendable {
    /// Shrinks a PNG, JPEG, HEIC, WebP, AVIF, TIFF or GIF as far as `quality` allows within
    /// `budget`, keeping its format and the metadata `metadata` keeps: a copied image (#114) or a
    /// file. With no budget the full search runs to its end (#172).
    /// `encoders` holds every encoder choice (#198). With `shrinkHDR` off ("Shrink HDR images",
    /// #171), an HDR JPEG only has its metadata blanked in place, as before #171: never
    /// `hdrShrunk`. With `pureRustPNG` on ("Pure-Rust PNG compression", #183), oxipng deflates
    /// with zenflate in place of libdeflate, here and in `optimizeFast` and `convert`: the same
    /// bytes, by another back end. With `ownPNGQuantizer` on ("Own PNG quantizer", #184), lossy PNG
    /// palettes come from the engine's own quantizer instead of libimagequant, here and in
    /// `convert`. With `pureRustJPEG` on ("Pure-Rust JPEG encoder", #186), JPEGs are encoded by
    /// zenjpeg instead of jpegli and mozjpeg, an HDR JPEG's images included, here and in
    /// `convert`. `pureRustWebP` is read by `convert` only.
    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> OptimizeOutcome
    /// The first tier (#28): a fast, lossless result, whatever the preset, with no quality search.
    /// A JPEG only loses the metadata `metadata` removes. Of `encoders`, only `pureRustPNG` counts.
    func optimizeFast(_ image: Data, metadata: MetadataPolicy, encoders: EncoderSwitches) async throws(EngineFailure) -> OptimizeOutcome
    /// The smallest image in `format` that meets `quality`, converted from the other format when
    /// needed, with the metadata `metadata` keeps. Unlike `optimize`, the result may be larger
    /// than the input. With `encoders`' `pureRustWebP` on ("Pure-Rust WebP encoder", #185), lossy
    /// WebP is encoded by zenwebp instead of libwebp; `shrinkHDR` does not count. A WAV, AIFF or
    /// FLAC sound (#139) converts to an MP3 or an AAC file (`.mp3`, `.m4a`) at Balanced or
    /// Smallest, with its tags and its cover art, and reads none of `encoders`.
    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> Data
    /// Like `convert`, with `budget`: a paste target's format (#7) has
    /// `DecoderHelper.optimizerBudget`, and a shrunk file's output format (#159) none, so its
    /// search runs to its end, as a file's shrink does (ADR-0002). By default `convert`, for
    /// engines with no time budget.
    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?,
        encoders: EncoderSwitches
    ) async throws(EngineFailure) -> Data
    /// Decodes the first frame of an image to RGBA8.
    func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage
    /// Fit under (#121): the best image in `format` of at most `maxBytes` bytes, from `quality`'s
    /// own result down: lower quality first, then a smaller size only when the lowest quality is
    /// still too large. `format` is the image's own, or WebP or AVIF for a PNG or a JPEG (#246):
    /// then the image is fitted from its own pixels, starting from its Convert result. No time
    /// limit, as the full search (#172). The other arguments are as for `optimize`, but an HDR
    /// JPEG is always shrunk: `shrinkHDR` does not count.
    func fit(
        _ image: Data, under maxBytes: Int, as format: ImageType, quality: QualityPreset, metadata: MetadataPolicy,
        encoders: EncoderSwitches
    ) async throws(EngineFailure) -> FitOutcome
    /// Crops an image to `crop` (#118), in the image as it shows (`shownSize`), when given, and
    /// downscales it to `percent` (1 to 100) of the crop's width and height, with its longest
    /// side at most `longestSide` (Maximum size, #119) when given, then optimizes it at
    /// `quality` in its format, with the metadata `metadata` keeps, its color profile and
    /// orientation (#116). No time limit, as a full search. Fails for an HDR, animated,
    /// multi-page or CMYK image, and for a crop that is not inside the image. `encoders` counts
    /// as for `optimize`.
    func downscale(
        _ image: Data, cropTo crop: PixelRect?, toPercent percent: Int, longestSide: Int?, quality: QualityPreset,
        metadata: MetadataPolicy, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> DownscaledImage
    /// Like `downscale`, with `budget` for the quality search: a paste's halved Retina screenshot
    /// (#120) has `DecoderHelper.optimizerBudget`. Nil is no time limit. By default `downscale`,
    /// for engines with no time budget.
    func downscale(
        _ image: Data, cropTo crop: PixelRect?, toPercent percent: Int, longestSide: Int?, quality: QualityPreset,
        metadata: MetadataPolicy, budget: Duration?, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> DownscaledImage
    /// The size an image shows at, by its orientation (#118): a crop is in this size.
    func shownSize(of image: Data) async throws(EngineFailure) -> PixelSize
    /// Shrinks the MP4 or MOV (`type`) that `input` reads into `output`, an empty file open for
    /// writing, at `quality` and with the metadata `metadata` keeps (#125). The helper reads and
    /// writes through the handles: no video bytes cross XPC. `output` is written only when the
    /// outcome is `.shrunk`. No time limit but a hang guard.
    func shrinkVideo(
        input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset, metadata: MetadataPolicy
    ) async throws(EngineFailure) -> VideoOutcome
    /// Encodes the MP4 or MOV (`type`) that `input` reads again at `size` into `output`, an empty
    /// file open for reading and writing, cropped to `crop` first when given (#129): the capsule's
    /// minus button and Crop. Both are as the picture shows; `size` has even sides. At `quality`,
    /// with the metadata `metadata` keeps, the audio and the duration kept; always written. No
    /// video bytes cross XPC. No time limit but a hang guard.
    func resizeVideo(
        input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset, metadata: MetadataPolicy,
        size: PixelSize, crop: PixelRect?
    ) async throws(EngineFailure) -> VideoResult
    /// Shrinks the PDF that `input` reads into `output`, an empty file open for reading and
    /// writing, at `quality` and with the metadata `metadata` keeps (#134). The helper reads and
    /// writes through the handles: no PDF bytes cross XPC. `output` holds the result only when
    /// the outcome is `.shrunk`. A digitally signed PDF is left as it is, `.signed`, unless
    /// `shrinkSigned` (#135). No time limit but a hang guard.
    func shrinkPDF(
        input: FileHandle, output: FileHandle, quality: QualityPreset, metadata: MetadataPolicy, shrinkSigned: Bool
    ) async throws(EngineFailure) -> PDFOutcome
    /// Fit under for a PDF (#136): shrinks the PDF that `input` reads into `output`, an empty file
    /// open for reading and writing, to at most `maxBytes` bytes, from `quality`'s own shrink
    /// down: lower image quality first, then lower image resolution; text and vectors are never
    /// rasterized. `output` holds the result only when the outcome is `.fitted`. A signed PDF
    /// does not fit unless `shrinkSigned` (#135). No PDF bytes cross XPC. No time limit but a
    /// hang guard; a cancel of the calling task ends it in the helper too.
    func fitPDF(
        input: FileHandle, output: FileHandle, under maxBytes: Int, quality: QualityPreset, metadata: MetadataPolicy,
        shrinkSigned: Bool
    ) async throws(EngineFailure) -> PDFFitOutcome
    /// Converts the MP4 or MOV (`type`) that `input` reads into an animated GIF (#126), written
    /// into `output`, an empty file open for reading and writing, at `quality`: the helper
    /// decodes the frames and gifski encodes them. Audio is dropped. Returns the GIF's size. No
    /// video or GIF bytes cross XPC. No time limit but a hang guard.
    func convertVideoToGIF(
        input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset
    ) async throws(EngineFailure) -> Int
    /// Converts the MP4 or MOV (`type`) that `input` reads into a WebM of AV1 video and Opus
    /// sound (#130), written into `output`, an empty file open for reading and writing, at
    /// `quality`: the helper decodes the frames and the sound, and rav1e and libopus encode them.
    /// Returns the WebM's size. No video or WebM bytes cross XPC. No time limit but a hang guard
    /// that grows with the video's `facts` (`DecoderHelper.webmTimeout(for:)`).
    func convertVideoToWebM(
        input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset, facts: VideoFacts
    ) async throws(EngineFailure) -> Int
    /// Writes the MP4 or MOV (`type`) that `input` reads again without its audio tracks (#127),
    /// into `output`, an empty file open for reading and writing: the helper copies the video
    /// track's samples as they are, and keeps the metadata `metadata` keeps. Returns the new
    /// file's size. No video bytes cross XPC. No time limit but a hang guard.
    func removeAudio(
        input: FileHandle, output: FileHandle, type: ImageType, metadata: MetadataPolicy
    ) async throws(EngineFailure) -> Int
}

public extension Engine {
    /// By default, no downscale: for engines that only shrink.
    func downscale(
        _ image: Data, cropTo crop: PixelRect?, toPercent percent: Int, longestSide: Int?, quality: QualityPreset,
        metadata: MetadataPolicy, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> DownscaledImage {
        throw .rejected("this engine does not downscale")
    }

    func downscale(
        _ image: Data, cropTo crop: PixelRect?, toPercent percent: Int, longestSide: Int?, quality: QualityPreset,
        metadata: MetadataPolicy, budget: Duration?, encoders: EncoderSwitches
    ) async throws(EngineFailure) -> DownscaledImage {
        try await downscale(
            image, cropTo: crop, toPercent: percent, longestSide: longestSide, quality: quality, metadata: metadata,
            encoders: encoders
        )
    }

    /// By default, no video: for engines that only shrink images.
    func shrinkVideo(
        input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset, metadata: MetadataPolicy
    ) async throws(EngineFailure) -> VideoOutcome {
        throw .rejected("this engine does not shrink videos")
    }

    /// By default, no new size: for engines that only shrink images.
    func resizeVideo(
        input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset, metadata: MetadataPolicy,
        size: PixelSize, crop: PixelRect?
    ) async throws(EngineFailure) -> VideoResult {
        throw .rejected("this engine does not resize videos")
    }

    /// By default, no GIF: for engines that only shrink images.
    func convertVideoToGIF(
        input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset
    ) async throws(EngineFailure) -> Int {
        throw .rejected("this engine does not convert videos")
    }

    /// By default, no WebM: for engines that only shrink images.
    func convertVideoToWebM(
        input: FileHandle, output: FileHandle, type: ImageType, quality: QualityPreset, facts: VideoFacts
    ) async throws(EngineFailure) -> Int {
        throw .rejected("this engine does not convert videos")
    }

    /// By default, no audio removal: for engines that only shrink images.
    func removeAudio(
        input: FileHandle, output: FileHandle, type: ImageType, metadata: MetadataPolicy
    ) async throws(EngineFailure) -> Int {
        throw .rejected("this engine does not remove audio")
    }

    /// By default, no PDF: for engines that only shrink images.
    func shrinkPDF(
        input: FileHandle, output: FileHandle, quality: QualityPreset, metadata: MetadataPolicy, shrinkSigned: Bool
    ) async throws(EngineFailure) -> PDFOutcome {
        throw .rejected("this engine does not shrink PDFs")
    }

    /// By default, no PDF: for engines that only shrink images.
    func fitPDF(
        input: FileHandle, output: FileHandle, under maxBytes: Int, quality: QualityPreset, metadata: MetadataPolicy,
        shrinkSigned: Bool
    ) async throws(EngineFailure) -> PDFFitOutcome {
        throw .rejected("this engine does not fit PDFs")
    }

    /// By default, no size: for engines that only shrink.
    func shownSize(of image: Data) async throws(EngineFailure) -> PixelSize {
        throw .rejected("this engine does not read sizes")
    }

    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration?,
        encoders: EncoderSwitches
    ) async throws(EngineFailure) -> Data {
        try await convert(image, to: format, quality: quality, metadata: metadata, encoders: encoders)
    }
}

extension Engine {
    /// Whether `image` has a pixel that is not fully opaque, from the engine's decode: what
    /// makes it refuse a JPEG (#159, #122).
    func hasTransparency(_ image: Data) async -> Bool {
        guard let decoded = try? await decode(image), decoded.isValid else { return false }
        return decoded.rgba.withUnsafeBytes { bytes in
            stride(from: 3, to: bytes.count, by: 4).contains { bytes[$0] != 255 }
        }
    }
}
