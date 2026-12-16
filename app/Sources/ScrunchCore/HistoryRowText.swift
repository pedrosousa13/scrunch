import Foundation

/// The text of a History or Recent row (docs/design/README.md, "History"): "2.4 MB → **380 KB**",
/// then "−84%, PNG, just now". An HDR entry with its metadata removed (#13) is the same size on
/// both sides, so it shows its HDR outcome where a shrink shows the percent change: "HDR lost,
/// JPEG, just now". An HDR entry that got smaller (#171) shows both: "−84%, HDR kept, JPEG". A
/// file saved in another format (#159) shows both formats, in History and in Recent: "−84%,
/// PNG → WebP, just now".
public struct HistoryRowText: Sendable {
    public let entry: HistoryEntry

    public init(_ entry: HistoryEntry) {
        self.entry = entry
    }

    /// "−84%", or the HDR outcome: "HDR kept, metadata removed", "HDR lost", or "−84%, HDR kept"
    /// for an HDR entry that got smaller.
    public var change: String {
        if let skipped = entry.skipped { return "Skipped: \(skipped.reason.capsuleLabel)" }
        switch entry.hdr {
        case nil: return FileSize.change(from: entry.originalSize, to: entry.optimizedSize)
        case .kept? where isSmaller: return "\(FileSize.change(from: entry.originalSize, to: entry.optimizedSize)), HDR kept"
        case .kept?: return "HDR kept, metadata removed"
        case .lost?: return "HDR lost"
        }
    }

    /// An HDR entry is the same size on both sides but when it got smaller (#171).
    private var isSmaller: Bool { entry.optimizedSize < entry.originalSize }

    /// "−84%, PNG, just now"; the format only in History, but both formats of a converted file
    /// everywhere.
    public func detail(showsFormat: Bool, now: Date) -> String {
        joined(change, format: formats?.label ?? entry.optimizedType.name, showsFormat: showsFormat, now: now)
    }

    /// "84 percent smaller, PNG, just now": no minus sign for VoiceOver.
    public func spokenDetail(showsFormat: Bool, now: Date) -> String {
        let percent = FileSize.spokenChange(from: entry.originalSize, to: entry.optimizedSize)
        let spoken = switch entry.hdr {
        case _ where entry.skipped != nil: change
        case nil: percent
        case .kept? where isSmaller: "\(percent), HDR kept"
        default: change
        }
        return joined(spoken, format: formats?.spokenLabel ?? entry.optimizedType.name, showsFormat: showsFormat, now: now)
    }

    /// What VoiceOver reads for the sizes: "Shrunk from 2.4 megabytes to 380 kilobytes, 84
    /// percent smaller", or for an HDR entry of the same size "2.4 megabytes, same size".
    public var sizesLabel: String {
        if entry.skipped != nil { return "\(FileSize.spoken(entry.originalSize)), left as it is" }
        guard entry.hdr == nil || isSmaller else { return "\(FileSize.spoken(entry.originalSize)), same size" }
        return ResultCapsule(.replaced(before: entry.originalSize, after: entry.optimizedSize))?.accessibilityLabel ?? ""
    }

    /// Copy Again's tooltip. An HDR entry of the same size does not say "smaller".
    public var copyAgainHelp: String {
        entry.hdr == nil || isSmaller
            ? "Put the smaller image on the clipboard again"
            : "Put the image with its metadata removed on the clipboard again"
    }

    /// Compare shows the two images side by side to judge a lossy change. It shows decoded
    /// pixels, which do not show the HDR, so an HDR entry has no Compare: one with its metadata
    /// removed would look the same on both sides, and one that got smaller (#171) would be
    /// judged without its HDR. A file saved as WebP or AVIF (#159) has none either: the engine
    /// does not decode those.
    public var hasCompare: Bool { entry.hdr == nil && entry.skipped == nil && entry.optimizedType.isDecodable }

    /// The formats of a file saved in another format (#159); nil for one that kept its format.
    private var formats: FormatChange? { FormatChange(from: entry.originalType, to: entry.optimizedType) }

    private func joined(_ change: String, format: String, showsFormat: Bool, now: Date) -> String {
        ([change] + (showsFormat || formats != nil ? [format] : []) + [RelativeTime.string(entry.date, now: now)])
            .joined(separator: ", ")
    }
}

extension ImageType {
    /// "PNG", "JPEG", "WebP", "AVIF", "HEIC", "TIFF", "GIF", and the sounds (#139): "WAV",
    /// "AIFF", "FLAC", "MP3", "AAC".
    public var name: String {
        switch self {
        case .png: return "PNG"
        case .jpeg: return "JPEG"
        case .webp: return "WebP"
        case .avif: return "AVIF"
        case .heic: return "HEIC"
        case .tiff: return "TIFF"
        case .gif: return "GIF"
        case .mp4: return "MP4"
        case .mov: return "MOV"
        case .wav: return "WAV"
        case .aiff: return "AIFF"
        case .flac: return "FLAC"
        case .mp3: return "MP3"
        case .m4a: return "AAC"
        case .pdf: return "PDF"
        case .webm: return "WebM"
        }
    }

    /// The file name extension of a file Scrunch writes in this format (#159).
    public var fileExtension: String {
        switch self {
        case .png: return "png"
        case .jpeg: return "jpg"
        case .webp: return "webp"
        case .avif: return "avif"
        case .heic: return "heic"
        case .tiff: return "tiff"
        case .gif: return "gif"
        case .mp4: return "mp4"
        case .mov: return "mov"
        case .wav: return "wav"
        case .aiff: return "aiff"
        case .flac: return "flac"
        case .mp3: return "mp3"
        case .m4a: return "m4a"
        case .pdf: return "pdf"
        case .webm: return "webm"
        }
    }
}
