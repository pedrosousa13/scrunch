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

    /// The type a shrunk file of type `original` is saved as.
    public func type(for original: ImageType) -> ImageType {
        switch self {
        case .sameAsOriginal: return original
        case .webp: return .webp
        case .avif: return .avif
        case .jpeg: return .jpeg
        case .png: return .png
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

    /// Nil when the file kept its format.
    public init?(from: ImageType, to: ImageType) {
        guard from != to else { return nil }
        self.from = from
        self.to = to
    }

    /// "PNG → WebP".
    public var label: String { "\(from.name) → \(to.name)" }
    /// "PNG to WebP", for VoiceOver.
    public var spokenLabel: String { "\(from.name) to \(to.name)" }
}

extension ImageType {
    /// Whether the decoder helper decodes this format, as Compare needs: PNG, JPEG, HEIC (#161)
    /// and TIFF (#164). WebP and AVIF are output only (#159).
    public var isDecodable: Bool {
        switch self {
        case .png, .jpeg, .heic, .tiff: true
        case .webp, .avif: false
        }
    }

    /// Whether the engine's conversion into this format loses detail even at Lossless: JPEG (at
    /// its top quality) and AVIF (at 95). PNG and WebP are lossless at Lossless.
    var isLossyOutput: Bool { self == .jpeg || self == .avif }

    /// Why a conversion into this format at `quality` is refused before it starts, for a file
    /// saved in another format (#159) and Convert (#122): at Lossless, a JPEG or an AVIF, which
    /// the engine encodes lossy even then. Nil when it may run.
    func conversionRefusal(at quality: QualityPreset) -> SkipReason? {
        quality == .lossless && isLossyOutput ? .lossyFormatAtLossless : nil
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
