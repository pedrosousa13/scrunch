import Foundation
import ScrunchDecoderProtocol
import ScrunchServiceProtocol

/// Answers a `ShrinkRequest` that came over the local interface (#141), whatever carried it: the
/// XPC service (`LocalInterface`) in the app, a test without it.
public protocol ShrinkRequestHandling: Sendable {
    /// Shrinks each file of `request`, whose handles are in `handles`, and says what happened to
    /// each, in order.
    func handle(_ request: ShrinkRequest, handles: [FileHandle]) async -> ShrinkResponse
}

/// Shrinks the files of a request with the drop's shrink (`DroppedFileShrinker`), queued behind
/// any drop, at Settings' options but for the request's preset. Each file keeps its format, and
/// Settings' output folder does not apply: the caller chose where each file goes when it opened
/// the handles.
public struct ShrinkRequestHandler: ShrinkRequestHandling {
    private let shrinker: DroppedFileShrinker
    private let options: @Sendable () -> DroppedFileShrinker.Options

    /// - Parameter options: the options of a drop, read for each request;
    ///   `DroppedFileShrinker.Options(settings:alwaysInPlace:)` in the app.
    public init(shrinker: DroppedFileShrinker, options: @escaping @Sendable () -> DroppedFileShrinker.Options) {
        self.shrinker = shrinker
        self.options = options
    }

    public func handle(_ request: ShrinkRequest, handles: [FileHandle]) async -> ShrinkResponse {
        var options = options()
        if let preset = request.preset { options.quality = preset }
        options.outputFormat = .sameAsOriginal
        // A handle takes no dates or tags from the app (`DroppedFileShrinker.write`).
        options.keepFileAttributes = false
        var results = [ShrinkFileResult](repeating: .failed("no file handle for this file"), count: request.files.count)
        let open = request.files.enumerated().compactMap { index, file -> (Int, DroppedFileShrinker.OpenFile)? in
            guard handles.indices.contains(file.input), handles.indices.contains(file.output) else { return nil }
            // Writing into the file being read would damage it when a run fails partway.
            guard file.input != file.output else {
                results[index] = .failed("the output is the input; give a new file for the result")
                return nil
            }
            return (index, DroppedFileShrinker.OpenFile(input: handles[file.input], output: handles[file.output]))
        }
        let outcomes = await shrinker.enqueue(open.map(\.1), options: options).value
        for ((index, file), outcome) in zip(open, outcomes) {
            results[index] = Self.result(of: outcome, input: file.input)
        }
        return ShrinkResponse(files: results)
    }

    /// One file's outcome as the caller reads it.
    static func result(of outcome: ClipboardOutcome, input: FileHandle) -> ShrinkFileResult {
        switch outcome {
        case let .replaced(before, after, _, _, _):
            return .shrunk(inputSize: before, outputSize: after)
        case let .unchanged(size, reason):
            return .unchanged(reason.text, inputSize: size)
        case let .skipped(reason):
            var info = stat()
            let size = fstat(input.fileDescriptor, &info) == 0 ? Int(info.st_size) : nil
            return .skipped(reason == .fileNotAvailable ? "the file could not be read" : reason.summary, inputSize: size)
        case let .failed(reason):
            return .failed(reason)
        // Never for a file: only a clipboard run or the user's Cancel ends so.
        case .filesReplaced, .hdrMetadataRemoved, .hdrFlattened, .noImage, .cancelled, .filesCancelled,
            .clipboardChanged, .accessDenied:
            return .failed(outcome.summary)
        }
    }
}

extension UnchangedReason {
    /// Why a file was left as it was, for the caller of the local interface.
    var text: String {
        switch self {
        case .alreadyOptimal: "already optimal"
        case .outOfTime: "ran out of time"
        case .encodeFailed: "could not encode a smaller file"
        case .hdr, .hdrShrunk, .hdrFlattened: "HDR image"
        case .animated: "animated image"
        case .multiPage: "multi-page image"
        }
    }
}
