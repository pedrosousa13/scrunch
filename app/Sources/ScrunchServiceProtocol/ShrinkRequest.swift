import Foundation
import ScrunchDecoderProtocol

/// What another process asks the app to shrink, over the local interface (#141, ADR-0001
/// amendment 2026-12-11): the scrunch command, the MCP server (#146) and other apps
/// (docs/local-interface.md). The files travel as file handles next to the request, never as
/// paths, so the app gets no new file access: the caller opens each file itself. The sandbox does
/// not let the app read or write an extended attribute through a handle, so the caller checks and
/// writes the **Shrunk mark** (`ShrunkMark`) itself, and decides whether a file with the mark
/// shrinks again, as the scrunch command's --force does: the app shrinks every file it gets,
/// whatever "Skip files Scrunch already shrank" says.
public struct ShrinkRequest: Codable, Equatable, Sendable {
    /// One file: indexes into the handles sent with the request. `input` is open for reading.
    /// `output` is a new, empty file the caller made for the result, written only when the file
    /// shrinks; never the same index as `input`, which the app refuses. To shrink in place, the
    /// caller makes the new file beside the original and renames it over the original once the
    /// app answers, as the scrunch command does: a run that fails partway leaves the original as
    /// it was.
    public struct File: Codable, Equatable, Sendable {
        public var input: Int
        public var output: Int
        /// The id of the backup the scrunch command made of the original in its own folder
        /// (#256), before it sent the request; nil when it made none. History records it with
        /// `path`, so its Restore can show `scrunch restore` for the file.
        public var backup: UUID?
        /// The file's path, for History and the backup's record only: it gives the app no access
        /// to the file. Nil when there is no `backup`.
        public var path: String?

        public init(input: Int, output: Int, backup: UUID? = nil, path: String? = nil) {
            self.input = input
            self.output = output
            self.backup = backup
            self.path = path
        }
    }

    /// Who sends a request.
    public enum Client: String, Codable, Sendable {
        /// The MCP server (#146), for an AI agent: the app answers only while "Allow AI agents
        /// (MCP)" is on in Settings.
        case agent
    }

    /// The formats an image converts to (#146), as Convert Files offers them (#142).
    public enum Format: String, Codable, CaseIterable, Sendable {
        case webp
        case avif
        case jpeg
        case png

        /// The extension of a file in this format.
        public var fileExtension: String {
            switch self {
            case .webp: "webp"
            case .avif: "avif"
            case .jpeg: "jpg"
            case .png: "png"
            }
        }
    }

    /// The size each image is resized to (#146), as Resize Images offers it (#142).
    public enum Resize: Codable, Equatable, Sendable {
        /// Its longest side, in pixels. An image at or under it is skipped.
        case longestSide(Int)
        /// A share of its width and height, in percent.
        case percent(Int)
    }

    /// The preset to shrink at; nil for the one chosen in Settings.
    public var preset: QualityPreset?
    public var files: [File]
    /// Nil for the scrunch command.
    public var client: Client?
    /// Convert each image to this format, even when larger, in place of a shrink. The caller
    /// gives a new file under the format's extension: the result never goes over the original.
    /// The app refuses a format or a resize from a client other than `.agent`.
    public var format: Format?
    /// Resize each image to this size, in place of a shrink, even when not smaller.
    public var resize: Resize?
    /// True when the caller names each new file from its result's format (#256), as the scrunch
    /// command does: the preset's output format then applies, as for a drop, and each result says
    /// its format (`ShrinkFileResult.format`). Nil or false: each file keeps its format, as for
    /// a caller written before this key. Not for the MCP server.
    public var acceptsFormatChange: Bool?

    public init(
        preset: QualityPreset?, files: [File], client: Client? = nil, format: Format? = nil, resize: Resize? = nil,
        acceptsFormatChange: Bool? = nil
    ) {
        self.preset = preset
        self.files = files
        self.client = client
        self.format = format
        self.resize = resize
        self.acceptsFormatChange = acceptsFormatChange
    }

    /// The request as it travels to the app.
    public func wire() throws -> Data {
        try JSONEncoder().encode(self)
    }

    public init(wire: Data) throws {
        self = try JSONDecoder().decode(Self.self, from: wire)
    }
}

/// What the app did with each file of a `ShrinkRequest`, in request order, or why it could do
/// nothing (`error`). The scrunch command prints it as JSON (`json()`), with each file's paths.
public struct ShrinkResponse: Codable, Equatable, Sendable {
    public var files: [ShrinkFileResult]
    public var error: String?
    /// Whether "Keep file dates and tags" is on (#256): the sandbox does not let the app set dates
    /// or extended attributes through a handle, so the scrunch command copies them itself. Nil in
    /// what the command prints.
    public var keepsFileDatesAndTags: Bool?

    public init(files: [ShrinkFileResult] = [], error: String? = nil, keepsFileDatesAndTags: Bool? = nil) {
        self.files = files
        self.error = error
        self.keepsFileDatesAndTags = keepsFileDatesAndTags
    }

    /// The run failed: it has an error, or a file failed. A file left as it was or skipped is no
    /// failure.
    public var failed: Bool {
        error != nil || files.contains { $0.status == .failed }
    }

    /// The response as it travels back to the caller.
    public func wire() throws -> Data {
        try JSONEncoder().encode(self)
    }

    public init(wire: Data) throws {
        self = try JSONDecoder().decode(Self.self, from: wire)
    }

    /// The JSON the scrunch command prints: keys sorted, indented, slashes as they are.
    public func json() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        // Plain strings and numbers only: encoding cannot fail.
        return (try? encoder.encode(self)) ?? Data()
    }
}

/// What happened to one file. The app fills in the status, sizes and reason; the caller, which
/// knows the paths, fills in `input` and `output`.
public struct ShrinkFileResult: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        /// Written smaller, to the output.
        case shrunk
        /// Converted to the request's format (#146), and written to the output, even when larger.
        case converted
        /// Resized to the request's size (#146), and written to the output.
        case resized
        /// Read and searched, but left as it was: nothing smaller, or an image Scrunch keeps as
        /// it is, such as an HDR HEIC. `reason` says why.
        case unchanged
        /// Not shrunk, for `reason`, such as a file Scrunch already shrank.
        case skipped
        /// Something went wrong; `reason` says what.
        case failed
    }

    public var status: Status
    /// The path of the file given.
    public var input: String?
    /// The path of the file written; only when it shrank.
    public var output: String?
    public var inputSize: Int?
    public var outputSize: Int?
    public var reason: String?
    /// The extension of the result's format, such as "webp", when the preset's output format
    /// saved it in another format than the original's (#256, #159); nil when it kept its format.
    /// The caller names the new file with it.
    public var format: String?

    public init(
        status: Status, input: String? = nil, output: String? = nil, inputSize: Int? = nil, outputSize: Int? = nil,
        reason: String? = nil, format: String? = nil
    ) {
        self.status = status
        self.input = input
        self.output = output
        self.inputSize = inputSize
        self.outputSize = outputSize
        self.reason = reason
        self.format = format
    }

    public static func shrunk(inputSize: Int, outputSize: Int) -> Self {
        Self(status: .shrunk, inputSize: inputSize, outputSize: outputSize)
    }

    public static func unchanged(_ reason: String, inputSize: Int) -> Self {
        Self(status: .unchanged, inputSize: inputSize, reason: reason)
    }

    public static func skipped(_ reason: String, inputSize: Int? = nil) -> Self {
        Self(status: .skipped, inputSize: inputSize, reason: reason)
    }

    public static func failed(_ reason: String) -> Self {
        Self(status: .failed, reason: reason)
    }
}
