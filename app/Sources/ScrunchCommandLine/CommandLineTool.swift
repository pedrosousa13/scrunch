import Foundation
import ScrunchServiceProtocol

/// The way to the running app's local interface (#141): `XPCShrinkServiceConnection`, or a fake in
/// a test.
public protocol ShrinkServiceConnection: Sendable {
    /// Sends `request` with its file handles and waits for the app's answer. Throws a
    /// `ShrinkServiceFailure` when the app cannot be reached or the connection breaks.
    func shrink(_ request: ShrinkRequest, handles: [FileHandle]) async throws -> ShrinkResponse
    /// The app's settings, for the MCP server (#146), or why it does not give them. Throws a
    /// `ShrinkServiceFailure` when the app cannot be reached or the connection breaks.
    func settings() async throws -> SettingsResponse
    /// The ids of the scrunch command's backups that the app's History still uses (#256). Throws
    /// a `ShrinkServiceFailure` when the app cannot be reached or the connection breaks.
    func backupsInUse() async throws -> Set<UUID>
}

/// Why the app's answer did not come, in words for the JSON's "error".
public struct ShrinkServiceFailure: Error, Equatable, Sendable {
    public let message: String

    public init(message: String) {
        self.message = message
    }

    /// The message of `error`: its own for a failure, else its description.
    static func message(of error: any Error) -> String {
        (error as? Self)?.message ?? "\(error)"
    }
}

/// The new files a run made and has not yet given as results (#141): the hidden files beside the
/// originals, and the files in the output folder. The command's SIGINT and SIGTERM handler
/// removes them, so Ctrl-C or kill leaves no `.name.scrunch-XXXXXX` behind. Thread safe.
public final class NewFiles: @unchecked Sendable {
    /// The command's own.
    public static let shared = NewFiles()
    private let lock = NSLock()
    private var paths: Set<String> = []

    public init() {}

    func add(_ path: String) {
        lock.withLock { _ = paths.insert(path) }
    }

    /// `path` is a result now, or deleted: a signal leaves it.
    func remove(_ path: String) {
        lock.withLock { _ = paths.remove(path) }
    }

    /// Deletes each new file not yet a result.
    public func removeAll() {
        let all = lock.withLock {
            defer { paths = [] }
            return paths
        }
        for path in all {
            unlink(path)
        }
    }
}

/// The scrunch command (#141): reads its arguments, opens each file itself, sends the handles to
/// the app, and prints one JSON object. The app gets no access to any path.
public enum CommandLineTool {
    public struct Output: Equatable, Sendable {
        public let standardOutput: String
        /// 0: done; 1: a file failed, or the app could not be reached; 2: wrong arguments.
        public let status: Int32
    }

    /// One file given: its path, and where its result goes once it is open.
    private struct Opened {
        let path: String
        /// Where the result ends up: `path` in place, or a new file in the output folder.
        let output: String
        /// In place: the new file and the file it replaces; `nil` into the output folder.
        let inPlace: InPlace?
        let file: ShrinkRequest.File

        /// The new file the app wrote the result into.
        var written: String { inPlace?.temporary ?? output }

        struct InPlace {
            /// The new hidden file beside the original that the app writes the result into,
            /// renamed over the original (`replace`) once it is smaller. The original itself is
            /// never written, so a run that fails partway leaves it as it was.
            let temporary: String
            /// The file `path` led to when `temporary` was made (#267). The result goes over it,
            /// not over what `path` leads to later, as a link in it can change meanwhile.
            let target: String
        }
    }

    /// - Parameter newFiles: where the run keeps its new files until they are results, for the
    ///   signal handler.
    public static func run(
        _ arguments: [String], currentDirectory: URL, connection: any ShrinkServiceConnection,
        newFiles: NewFiles = .shared
    ) async -> Output {
        let shrink: CommandLineArguments.Shrink
        switch CommandLineArguments.parse(arguments) {
        case .success(.help):
            return Output(standardOutput: CommandLineArguments.help + "\n", status: 0)
        // The command serves MCP itself (`MCPServer`), and never gets here with it.
        case .success(.mcp):
            return output(ShrinkResponse(error: "scrunch mcp runs the MCP server, which shrinks no file itself"), status: 2)
        case let .failure(error):
            return output(ShrinkResponse(error: "\(error.message); see scrunch --help"), status: 2)
        case let .success(.shrink(arguments)):
            shrink = arguments
        }
        let response = await self.shrink(shrink, currentDirectory: currentDirectory, connection: connection, newFiles: newFiles)
        return output(response, status: response.failed ? 1 : 0)
    }

    /// Runs `shrink` as the scrunch command does, for `client`: opens each file, sends the handles
    /// to the app, and puts each new file in place. What happened to each file, or why nothing
    /// could be done.
    static func shrink(
        _ shrink: CommandLineArguments.Shrink, client: ShrinkRequest.Client? = nil, currentDirectory: URL,
        connection: any ShrinkServiceConnection, newFiles: NewFiles
    ) async -> ShrinkResponse {
        var folder: URL?
        if let output = shrink.output {
            let url = URL(filePath: output, relativeTo: currentDirectory).standardizedFileURL
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isFolder),
                isFolder.boolValue
            else { return ShrinkResponse(error: "the output folder is not a folder: \(output)") }
            folder = url
        }
        var handles: [FileHandle] = []
        var results: [ShrinkFileResult] = []
        var opened: [(index: Int, Opened)] = []
        for path in shrink.files {
            let path = URL(filePath: path, relativeTo: currentDirectory).standardizedFileURL.path(percentEncoded: false)
            results.append(ShrinkFileResult(status: .failed, input: path))
            // The sandbox does not let the app read the mark through a handle.
            // A convert or resize (#146) is asked for whatever the file went through before.
            if shrink.format == nil, shrink.resize == nil, !shrink.force, ShrunkMark.isMarked(URL(filePath: path)) {
                var info = stat()
                let size = stat(path, &info) == 0 ? Int(info.st_size) : nil
                results[results.count - 1] = ShrinkFileResult(status: .skipped, input: path, inputSize: size, reason: "already shrunk")
                continue
            }
            switch open(path, into: folder, as: shrink.format, handles: &handles, newFiles: newFiles) {
            case let .success(file): opened.append((results.count - 1, file))
            case let .failure(failure): results[results.count - 1].reason = failure.reason
            }
        }
        if !opened.isEmpty {
            let request = ShrinkRequest(
                preset: shrink.preset, files: opened.map(\.1.file), client: client, format: shrink.format, resize: shrink.resize
            )
            let response: ShrinkResponse
            do {
                response = try await connection.shrink(request, handles: handles)
            } catch {
                removeNewFiles(opened.map(\.1), newFiles)
                return ShrinkResponse(error: ShrinkServiceFailure.message(of: error))
            }
            guard response.error == nil, response.files.count == opened.count else {
                removeNewFiles(opened.map(\.1), newFiles)
                return ShrinkResponse(error: response.error ?? "Scrunch answered for the wrong files")
            }
            for ((index, file), var result) in zip(opened, response.files) {
                result.input = file.path
                if [.shrunk, .converted, .resized].contains(result.status) {
                    result = finish(file, result, newFiles)
                } else {
                    removeNewFiles([file], newFiles)
                }
                results[index] = result
            }
        }
        return ShrinkResponse(files: results)
    }

    private static func output(_ response: ShrinkResponse, status: Int32) -> Output {
        Output(standardOutput: String(decoding: response.json(), as: UTF8.self) + "\n", status: status)
    }

    /// A shrunk file's result, once its new file is checked: in place, renamed over the
    /// original (`replace`). The file written gets the **Shrunk mark**: the app cannot write it
    /// (`ShrinkRequest`).
    private static func finish(_ file: Opened, _ shrunk: ShrinkFileResult, _ newFiles: NewFiles) -> ShrinkFileResult {
        var result = shrunk
        if let inPlace = file.inPlace {
            let (temporary, target) = (inPlace.temporary, inPlace.target)
            var original = stat()
            guard stat(target, &original) == 0 else {
                let reason = "could not find the file: \(String(cString: strerror(errno)))"
                removeNewFiles([file], newFiles)
                return ShrinkFileResult(status: .failed, input: file.path, inputSize: shrunk.inputSize, reason: reason)
            }
            // Never a shrink that is not smaller over the original, whatever the answer says. A
            // resize (#146) was asked for, whatever its size.
            var written = stat()
            guard stat(temporary, &written) == 0,
                shrunk.status != .shrunk || written.st_size < original.st_size
            else {
                removeNewFiles([file], newFiles)
                return ShrinkFileResult(status: .unchanged, input: file.path, inputSize: shrunk.inputSize, reason: "not smaller")
            }
            if let failure = replace(target, with: temporary) {
                removeNewFiles([file], newFiles)
                return ShrinkFileResult(status: .failed, input: file.path, inputSize: shrunk.inputSize, reason: failure.reason)
            }
        }
        newFiles.remove(file.written)
        result.output = file.output
        // In place, the file renamed over, not `path`: a link in it may lead elsewhere by now.
        ShrunkMark.mark(URL(filePath: file.inPlace?.target ?? file.output))
        return result
    }

    /// Renames `temporary` over `target`, the resolved path (`InPlace.target`), at once. It keeps
    /// the original's permissions and extended attributes, such as Finder **Tags**, but not its
    /// dates. The reason when it cannot.
    private static func replace(_ target: String, with temporary: String) -> Failure? {
        // Best effort: a file that cannot take them still shrinks.
        _ = copyfile(target, temporary, nil, copyfile_flags_t(COPYFILE_SECURITY | COPYFILE_XATTR))
        guard rename(temporary, target) == 0 else {
            return Failure("could not replace the file: \(String(cString: strerror(errno)))")
        }
        return nil
    }

    /// Opens `path` for reading, with a new, empty file for the result: in `folder`, or, in
    /// place, a hidden one beside the original (`InPlace.temporary`). Converted to a `format`
    /// (#146), the new file takes the format's extension, and goes beside the original when there
    /// is no `folder`: it is never renamed over it. Each handle goes in `handles`, and the new
    /// file in `newFiles`; the reason when the file cannot be opened.
    private static func open(
        _ path: String, into folder: URL?, as format: ShrinkRequest.Format?, handles: inout [FileHandle],
        newFiles: NewFiles
    ) -> Result<Opened, Failure> {
        let input = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        guard input >= 0 else { return .failure(Failure("could not open the file: \(String(cString: strerror(errno)))")) }
        handles.append(FileHandle(fileDescriptor: input, closeOnDealloc: true))
        let inputIndex = handles.count - 1
        let name = (path as NSString).lastPathComponent
        let folder = format == nil ? folder : folder ?? URL(filePath: (path as NSString).deletingLastPathComponent)
        let made: Result<(output: String, descriptor: Int32, inPlace: Opened.InPlace?), Failure> = if let folder {
            newFile(named: format.map { "\((name as NSString).deletingPathExtension).\($0.fileExtension)" } ?? name, in: folder)
                .map { ($0.0, $0.1, nil) }
        } else {
            temporaryFile(beside: path)
                .map { ($0.temporary, $0.descriptor, Opened.InPlace(temporary: $0.temporary, target: $0.target)) }
        }
        switch made {
        case let .success((output, descriptor, inPlace)):
            newFiles.add(output)
            handles.append(FileHandle(fileDescriptor: descriptor, closeOnDealloc: true))
            let file = ShrinkRequest.File(input: inputIndex, output: handles.count - 1)
            return .success(folder == nil
                ? Opened(path: path, output: path, inPlace: inPlace, file: file)
                : Opened(path: path, output: output, inPlace: nil, file: file))
        case let .failure(failure):
            handles.removeLast()
            return .failure(failure)
        }
    }

    /// Makes a new, empty, hidden file in the folder of the file `path` leads to, so a rename can
    /// put it over that file at once. Never replaces a file. The file's resolved path comes with
    /// the new file's, for the rename (`InPlace.target`).
    private static func temporaryFile(
        beside path: String
    ) -> Result<(temporary: String, descriptor: Int32, target: String), Failure> {
        guard let target = realpath(path, nil) else { return .failure(Failure("could not find the file: \(String(cString: strerror(errno)))")) }
        defer { free(target) }
        let real = String(cString: target)
        let folder = (real as NSString).deletingLastPathComponent
        var template = Array("\(folder)/.\((real as NSString).lastPathComponent).scrunch-XXXXXX".utf8CString)
        let descriptor = mkostemp(&template, O_CLOEXEC)
        guard descriptor >= 0 else {
            return .failure(Failure("could not make the new file beside the original: \(String(cString: strerror(errno)))"))
        }
        return .success((String(cString: template), descriptor, real))
    }

    /// Makes a new, empty file in `folder` under `name`, or, when that is taken, with " 2", " 3"
    /// and so on before the extension, as the app's output folder does. Never replaces a file.
    private static func newFile(named name: String, in folder: URL) -> Result<(String, Int32), Failure> {
        let stem = (name as NSString).deletingPathExtension
        let suffix = (name as NSString).pathExtension
        for number in 1...10_000 {
            let base = number == 1 ? stem : "\(stem) \(number)"
            let path = folder.appending(path: suffix.isEmpty ? base : "\(base).\(suffix)").path(percentEncoded: false)
            let descriptor = Darwin.open(path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o666)
            if descriptor >= 0 { return .success((path, descriptor)) }
            if errno != EEXIST { break }
        }
        return .failure(Failure("could not make the new file in the output folder: \(String(cString: strerror(errno)))"))
    }

    /// Deletes the new files made for `files`, which got no result: in the output folder, or
    /// beside the original.
    private static func removeNewFiles(_ files: [Opened], _ newFiles: NewFiles) {
        for file in files {
            unlink(file.written)
            newFiles.remove(file.written)
        }
    }

    private struct Failure: Error {
        let reason: String
        init(_ reason: String) { self.reason = reason }
    }
}
