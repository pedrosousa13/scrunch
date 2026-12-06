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
