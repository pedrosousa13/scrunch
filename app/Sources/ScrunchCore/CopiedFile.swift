import Foundation
import ScrunchServiceProtocol
import UniformTypeIdentifiers

/// Reads the image file the user copied (#65). Only the file the URL names is read: a symbolic
/// link there is not followed, and nothing is written. The bytes are not decoded here; the
/// engine does that, in the decoder helper.
enum CopiedFile {
    enum Read: Equatable {
        case image(Data, ImageType)
        /// An MP4 or MOV (#125): only its first bytes were read. The helper reads the rest
        /// through a file handle.
        case video(ImageType)
        case skipped(SkipReason)
    }

    static func read(_ url: URL, skipShrunkFiles: Bool = true) -> Read {
        if case let .skip(reason) = check(url, skipShrunkFiles: skipShrunkFiles) { return .skipped(reason) }
        guard let head = contents(of: url, upTo: signatureLength) else { return .skipped(.fileNotAvailable) }
        // The format the bytes are in, which the engine keeps; the name's extension can be wrong.
        if let type = ImageType(signatureOf: head), type.isVideo { return .video(type) }
        guard let data = contents(of: url) else { return .skipped(.fileNotAvailable) }
        guard let type = ImageType(signatureOf: data), !type.isVideo else { return .skipped(.unsupportedImage) }
        return .image(data, type)
    }

    /// How many bytes tell a video from an image: as many as `ImageType(signatureOf:)` reads.
    private static let signatureLength = 64

    /// Whether the file at `url` may be a PNG, a JPEG, a HEIC (#161), a WebP (#162), an AVIF
    /// (#163), a TIFF (#164), a GIF (#131), an MP4 or a MOV (#125) to read, from what the file
    /// system says about it, without reading it: `.optimize`, or `.skip` with the reason (#73). A
    /// file with Scrunch's mark that still matches (`ShrunkMark`) is skipped while
    /// `skipShrunkFiles` is on.
    static func check(_ url: URL, skipShrunkFiles: Bool = true) -> ClipboardDecision {
        guard url.isFileURL else { return .skip(.fileNotAvailable) }
        let keys: Set<URLResourceKey> = [.contentTypeKey, .isSymbolicLinkKey, .ubiquitousItemDownloadingStatusKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return .skip(.fileNotAvailable) }
        if values.isSymbolicLink == true { return .skip(.fileNotAvailable) }
        let decision = ClipboardPolicy.decideFile(
            contentType: values.contentType?.identifier, isMarked: skipShrunkFiles && ShrunkMark.isMarked(url)
        )
        guard decision == .optimize else { return decision }
        // An iCloud file that is not downloaded: reading it would wait for the download.
        if let status = values.ubiquitousItemDownloadingStatus, status != .current { return .skip(.fileNotAvailable) }
        return .optimize
    }

    /// The largest file read: the engine's largest image, 100 megapixels (`MAX_PIXELS`), as
    /// uncompressed RGBA. A larger PNG or JPEG cannot be an image the engine takes.
    static let maximumSize: off_t = 100_000_000 * 4

    /// The bytes of the regular file at `url`, or its first `limit` bytes; nil for a symbolic
    /// link, a folder, a pipe or a device, a whole file over `maximumSize`, or a file that cannot
    /// be read.
    private static func contents(of url: URL, upTo limit: Int? = nil) -> Data? {
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) } ?? -1
        }
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        if let limit { return try? handle.read(upToCount: limit) ?? Data() }
        guard info.st_size <= maximumSize else { return nil }
        return try? handle.readToEnd() ?? Data()
    }
}

extension CopiedFile {
    /// One run over files, copied (#65, #73) or dropped (#103): each item gets the decision
    /// `ClipboardPolicy.decideCopiedFiles` makes, and each PNG or JPEG is read and handed to
    /// `shrink`, one after another in order, each with its own full search. Every other item is
    /// skipped. Before each file after the first, `stop` may end the run with an
    /// outcome; a cancelled or changed-clipboard outcome, or a cancelled task, ends it too. One
    /// file reports as one copied image does: its sizes, HDR and Compare. `skipShrunkFiles` is
    /// "Skip files Scrunch already shrank" (#115). An MP4 or MOV (#125) goes to `video`, with no
    /// bytes read; with no `video`, it is skipped as a file that is not an image.
    static func shrinkEach(
        _ urls: [URL], skipShrunkFiles: Bool = true, stop: () async -> ClipboardOutcome? = { nil },
        shrink: (_ index: Int, _ data: Data, _ type: ImageType) async -> ClipboardOutcome,
        video: ((_ index: Int, _ type: ImageType) async -> ClipboardOutcome)? = nil
    ) async -> ClipboardOutcome {
        var decisions: [ClipboardDecision]
        switch ClipboardPolicy.decideCopiedFiles(urls.map { check($0, skipShrunkFiles: skipShrunkFiles) }) {
        case let .skip(reason): return .skipped(reason)
        case let .shrink(files): decisions = files
        }
        var outcomes: [ClipboardOutcome] = []
        files: for (index, url) in urls.enumerated() where decisions[index] == .optimize {
            if !outcomes.isEmpty, let stopped = await stop() {
                outcomes.append(stopped)
                break files
            }
            switch read(url, skipShrunkFiles: skipShrunkFiles) {
            case let .skipped(reason):
                decisions[index] = .skip(reason)
            case let .image(data, type):
                let outcome = await shrink(index, data, type)
                outcomes.append(outcome)
                if outcome == .cancelled || outcome == .clipboardChanged || Task.isCancelled { break files }
            case let .video(type):
                guard let video else {
                    decisions[index] = .skip(.notImageFile)
                    continue files
                }
                let outcome = await video(index, type)
                outcomes.append(outcome)
                if outcome == .cancelled || outcome == .clipboardChanged || Task.isCancelled { break files }
            }
        }
        if outcomes.isEmpty, case let .skip(reason) = ClipboardPolicy.decideCopiedFiles(decisions) { return .skipped(reason) }
        if urls.count == 1, let outcome = outcomes.first { return outcome }
        return ClipboardOptimizer.total(outcomes, of: urls.count)
    }
}
