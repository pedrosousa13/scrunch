import Foundation
import UniformTypeIdentifiers

/// Reads the image file the user copied (#65). Only the file the URL names is read: a symbolic
/// link there is not followed, and nothing is written. The bytes are not decoded here; the
/// engine does that, in the decoder helper.
enum CopiedFile {
    enum Read: Equatable {
        case image(Data, ImageType)
        case skipped(SkipReason)
    }

    static func read(_ url: URL) -> Read {
        guard url.isFileURL else { return .skipped(.fileNotAvailable) }
        let keys: Set<URLResourceKey> = [.contentTypeKey, .isSymbolicLinkKey, .ubiquitousItemDownloadingStatusKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return .skipped(.fileNotAvailable) }
        if values.isSymbolicLink == true { return .skipped(.fileNotAvailable) }
        if case let .skip(reason) = ClipboardPolicy.decideFile(contentType: values.contentType?.identifier) {
            return .skipped(reason)
        }
        // An iCloud file that is not downloaded: reading it would wait for the download.
        if let status = values.ubiquitousItemDownloadingStatus, status != .current { return .skipped(.fileNotAvailable) }
        guard let data = contents(of: url) else { return .skipped(.fileNotAvailable) }
        // The format the bytes are in, which the engine keeps; the name's extension can be wrong.
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return .image(data, .png) }
        if data.starts(with: [0xFF, 0xD8, 0xFF]) { return .image(data, .jpeg) }
        return .skipped(.unsupportedImage)
    }

    /// The largest file read: the engine's largest image, 100 megapixels (`MAX_PIXELS`), as
    /// uncompressed RGBA. A larger PNG or JPEG cannot be an image the engine takes.
    static let maximumSize: off_t = 100_000_000 * 4

    /// The bytes of the regular file at `url`; nil for a symbolic link, a folder, a pipe or a
    /// device, a file over `maximumSize`, or a file that cannot be read.
    private static func contents(of url: URL) -> Data? {
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) } ?? -1
        }
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= maximumSize else { return nil }
        return try? handle.readToEnd() ?? Data()
    }
}
