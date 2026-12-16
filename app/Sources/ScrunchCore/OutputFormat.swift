import Foundation

/// Settings > Formats > "When you shrink files" (#159): the format a shrunk file is saved in, one
/// per preset. It applies to files only (drops, the drop zone, Shrink with Scrunch and watched
/// folders); clipboard images keep their format and the paste-target formats (#7).
public enum OutputFormat: String, CaseIterable, Sendable {
    /// Each file keeps its own format. The default.
    case sameAsOriginal
    case webp
    case avif
    case jpeg
    case png

    /// The type a shrunk file of type `original` is saved as. A GIF (#131) stays a GIF whatever
    /// the choice: another format would lose its frames or its look. A sound (#139) is not an
    /// image, so the choice does not apply to it either: a WAV becomes an MP3, and an AIFF or a
    /// FLAC an AAC file (M4A).
    public func type(for original: ImageType) -> ImageType {
        if original == .gif { return .gif }
        if let sound = original.shrunkSoundType { return sound }
        return imageType ?? original
    }

    /// The type this format saves in; nil for `sameAsOriginal`.
    public var imageType: ImageType? {
        switch self {
        case .sameAsOriginal: nil
        case .webp: .webp
        case .avif: .avif
        case .jpeg: .jpeg
        case .png: .png
        }
    }

    /// What the popup in Settings shows.
    public var title: String {
        switch self {
        case .sameAsOriginal: return "Same as original"
        case .webp: return "WebP"
        case .avif: return "AVIF"
        case .jpeg: return "JPEG"
        case .png: return "PNG"
        }
    }
}

/// A shrunk file saved in another format than its original's (#159), as History, Recent and the
/// capsule show it: "PNG → WebP".
public struct FormatChange: Equatable, Sendable {
    public let from: ImageType
    public let to: ImageType
    /// The original is HDR and the new file is SDR: a GIF of an HDR video (#126), which says so.
    public let toSDR: Bool

    /// Nil when the file kept its format.
    public init?(from: ImageType, to: ImageType, toSDR: Bool = false) {
        guard from != to else { return nil }
        self.from = from
        self.to = to
        self.toSDR = toSDR
    }

    /// "PNG → WebP"; "HDR MOV → SDR GIF" when HDR became SDR.
    public var label: String { toSDR ? "HDR \(from.name) → SDR \(to.name)" : "\(from.name) → \(to.name)" }
    /// "PNG to WebP", for VoiceOver; "HDR MOV to SDR GIF".
    public var spokenLabel: String { toSDR ? "HDR \(from.name) to SDR \(to.name)" : "\(from.name) to \(to.name)" }
}

extension ImageType {
    /// `fileName` with this type's extension in place of its own: "Photo.png" as WebP is
    /// "Photo.webp".
    func renaming(_ fileName: String) -> String {
        "\((fileName as NSString).deletingPathExtension).\(fileExtension)"
    }

    /// Whether the decoder helper decodes this format, as Compare needs: PNG, JPEG, HEIC (#161)
    /// and TIFF (#164). WebP and AVIF are output only (#159). A GIF (#131) is shrunk frame by
    /// frame in the engine, which decodes no single image of it to compare. MP4 and MOV (#125)
    /// are not images, nor is a PDF (#134) or a WebM (#130).
    public var isDecodable: Bool {
        switch self {
        case .png, .jpeg, .heic, .tiff: true
        case .webp, .avif, .gif, .mp4, .mov, .wav, .aiff, .flac, .mp3, .m4a, .pdf, .webm: false
        }
    }

    /// The type a sound file (#139) is shrunk into: an MP3 for a WAV, an AAC file (M4A) for an
    /// AIFF or a FLAC. Nil for an image, a video, and for an MP3 or M4A, which Scrunch never reads.
    var shrunkSoundType: ImageType? {
        switch self {
        case .wav: .mp3
        case .aiff, .flac: .m4a
        default: nil
        }
    }

    /// Whether the engine's conversion into this format loses detail even at Lossless: JPEG (at
    /// its top quality) and AVIF (at 95). PNG and WebP are lossless at Lossless.
    var isLossyOutput: Bool { self == .jpeg || self == .avif }

    /// Why a conversion into this format at `quality` is refused before it starts, for a file
    /// saved in another format (#159) and Convert (#122): at Lossless, a JPEG or an AVIF, which
    /// the engine encodes lossy even then, or an MP3 or AAC sound (#139), which is always lossy.
    /// Nil when it may run.
    func conversionRefusal(at quality: QualityPreset) -> SkipReason? {
        guard quality == .lossless else { return nil }
        if isAudio { return .losslessPreset }
        return isLossyOutput ? .lossyFormatAtLossless : nil
    }
}

/// What a conversion into another format that the engine did not make comes to, for a file saved
/// in another format (#159) and Convert (#122).
enum ConversionFailure: Equatable {
    /// Cancel stopped it.
    case cancelled
    /// An HDR or animated HEIC (#161) or AVIF (#163), an animated WebP (#162), or an HDR or
    /// multi-page TIFF (#164): it stays as it is, never flattened or cut to one frame or page.
    case unchanged(UnchangedReason)
    /// The format cannot take it: a JPEG of an image with transparency, never flattened.
    case refused(SkipReason)
    /// The engine failed.
    case failed(EngineFailure)

    /// What `error`, from the engine's conversion of `image` into `format`, comes to.
    static func of(_ error: EngineFailure, converting image: Data, to format: ImageType, engine: any Engine) async -> Self {
        if error == .cancelled || Task.isCancelled { return .cancelled }
        if case let .unchanged(reason) = error { return .unchanged(reason) }
        if format == .jpeg, await engine.hasTransparency(image) { return .refused(.hasTransparency) }
        return .failed(error)
    }
}
