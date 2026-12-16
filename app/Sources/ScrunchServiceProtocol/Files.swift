import CryptoKit
import Foundation
import ScrunchDecoderProtocol

// What the app and the scrunch command (#256) do the same way with a file: the name a new file
// takes, the extension of its format, and the fingerprint a backup records.

extension ImageType {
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

    /// The format whose extension is `fileExtension`; nil when no format has it.
    public init?(fileExtension: String) {
        guard let type = Self.allCases.first(where: { $0.fileExtension == fileExtension }) else { return nil }
        self = type
    }
}

/// The first free name for a new file: `name` in `folder`, or, when that is taken, with " 2",
/// " 3" and so on before the extension, as the app's output folder names a file.
public enum FreeFileName {
    /// Calls `make` with each path in turn, up to `tries` of them, until it makes the file. `make`
    /// returns nil when it cannot, with `errno` set: EEXIST tries the next name, anything else
    /// stops. What `make` made; nil, with `errno` as `make` left it, when it made nothing.
    public static func first<Made>(
        for name: String, in folder: String, tries: Int = 10_000, _ make: (String) throws -> Made?
    ) rethrows -> Made? {
        let stem = (name as NSString).deletingPathExtension
        let suffix = (name as NSString).pathExtension
        for number in 1...tries {
            let base = number == 1 ? stem : "\(stem) \(number)"
            let path = (folder as NSString).appendingPathComponent(suffix.isEmpty ? base : "\(base).\(suffix)")
            if let made = try make(path) { return made }
            if errno != EEXIST { return nil }
        }
        return nil
    }
}

/// What a file is at one moment (#256), to tell later whether it changed since: History and the
/// scrunch command's backups record it for the file Scrunch left, and put the original back in
/// place only while the file still matches it.
public enum FileFingerprint {
    /// The file's size, its modification date to the nanosecond, and a SHA-256 hash of its bytes;
    /// nil when it cannot be read. The hash finds an edit that keeps the size and the modification
    /// date, as "Keep file dates and tags" does (#110): with it on, the date Scrunch leaves is the
    /// user's own.
    public static func of(_ path: String) -> String? {
        var info = stat()
        guard stat(path, &info) == 0,
            let bytes = try? Data(contentsOf: URL(filePath: path), options: .mappedIfSafe)
        else { return nil }
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return "\(info.st_size) \(info.st_mtimespec.tv_sec) \(info.st_mtimespec.tv_nsec) \(hash)"
    }
}
