import Foundation
import ScrunchServiceProtocol

/// The way to the running app's local interface (#141): `XPCShrinkServiceConnection`, or a fake in
/// a test.
public protocol ShrinkServiceConnection: Sendable {
    /// Sends `request` with its file handles and waits for the app's answer. Throws a
    /// `ShrinkServiceFailure` when the app cannot be reached or the connection breaks.
    func shrink(_ request: ShrinkRequest, handles: [FileHandle]) async throws -> ShrinkResponse
}

/// Why the app's answer did not come, in words for the JSON's "error".
public struct ShrinkServiceFailure: Error, Equatable, Sendable {
    public let message: String

    public init(message: String) {
        self.message = message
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
        /// The file the result goes into: `path` in place, or a new file in the output folder.
        let output: String
        let file: ShrinkRequest.File
    }

    public static func run(
        _ arguments: [String], currentDirectory: URL, connection: any ShrinkServiceConnection
    ) async -> Output {
        let shrink: CommandLineArguments.Shrink
        switch CommandLineArguments.parse(arguments) {
        case .success(.help):
            return Output(standardOutput: CommandLineArguments.help + "\n", status: 0)
        case let .failure(error):
            return output(ShrinkResponse(error: "\(error.message); see scrunch --help"), status: 2)
        case let .success(.shrink(arguments)):
            shrink = arguments
        }
        var folder: URL?
        if let output = shrink.output {
            let url = URL(filePath: output, relativeTo: currentDirectory).standardizedFileURL
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isFolder),
                isFolder.boolValue
            else { return Self.output(ShrinkResponse(error: "the output folder is not a folder: \(output)"), status: 1) }
            folder = url
        }
        var handles: [FileHandle] = []
        var results: [ShrinkFileResult] = []
        var opened: [(index: Int, Opened)] = []
        for path in shrink.files {
            let path = URL(filePath: path, relativeTo: currentDirectory).standardizedFileURL.path(percentEncoded: false)
            results.append(ShrinkFileResult(status: .failed, input: path))
            // The sandbox does not let the app read the mark through a handle.
            if !shrink.force, ShrunkMark.isMarked(URL(filePath: path)) {
                var info = stat()
                let size = stat(path, &info) == 0 ? Int(info.st_size) : nil
                results[results.count - 1] = ShrinkFileResult(status: .skipped, input: path, inputSize: size, reason: "already shrunk")
                continue
            }
            switch open(path, into: folder, handles: &handles) {
            case let .success(file): opened.append((results.count - 1, file))
            case let .failure(failure): results[results.count - 1].reason = failure.reason
            }
        }
        if !opened.isEmpty {
            let request = ShrinkRequest(preset: shrink.preset, files: opened.map(\.1.file))
            let response: ShrinkResponse
            do {
                response = try await connection.shrink(request, handles: handles)
            } catch {
                removeNewFiles(opened.map(\.1))
                let message = (error as? ShrinkServiceFailure)?.message ?? "\(error)"
                return output(ShrinkResponse(error: message), status: 1)
            }
            guard response.error == nil, response.files.count == opened.count else {
                removeNewFiles(opened.map(\.1))
                return output(ShrinkResponse(error: response.error ?? "Scrunch answered for the wrong files"), status: 1)
            }
            for ((index, file), var result) in zip(opened, response.files) {
                result.input = file.path
                if result.status == .shrunk {
                    result.output = file.output
                    // Nor write it: the mark is the caller's to write (`ShrinkRequest`).
                    ShrunkMark.mark(URL(filePath: file.output))
                } else {
                    removeNewFiles([file])
                }
                results[index] = result
            }
        }
        let response = ShrinkResponse(files: results)
        return output(response, status: response.failed ? 1 : 0)
    }

    private static func output(_ response: ShrinkResponse, status: Int32) -> Output {
        Output(standardOutput: String(decoding: response.json(), as: UTF8.self) + "\n", status: status)
    }

    /// Opens `path` for the request: for reading and writing in place, or for reading with a new,
    /// empty file for the result in `folder`. Each handle goes in `handles`; the reason when the
    /// file cannot be opened.
    private static func open(_ path: String, into folder: URL?, handles: inout [FileHandle]) -> Result<Opened, Failure> {
        let input = Darwin.open(path, (folder == nil ? O_RDWR : O_RDONLY) | O_CLOEXEC)
        guard input >= 0 else { return .failure(Failure("could not open the file: \(String(cString: strerror(errno)))")) }
        handles.append(FileHandle(fileDescriptor: input, closeOnDealloc: true))
        let inputIndex = handles.count - 1
        guard let folder else { return .success(Opened(path: path, output: path, file: .init(input: inputIndex, output: inputIndex))) }
        switch newFile(named: (path as NSString).lastPathComponent, in: folder) {
        case let .success((output, descriptor)):
            handles.append(FileHandle(fileDescriptor: descriptor, closeOnDealloc: true))
            return .success(Opened(path: path, output: output, file: .init(input: inputIndex, output: handles.count - 1)))
        case let .failure(failure):
            handles.removeLast()
            return .failure(failure)
        }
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

    /// Deletes the new files made in the output folder for `files`, which got no result.
    private static func removeNewFiles(_ files: [Opened]) {
        for file in files where file.output != file.path {
            unlink(file.output)
        }
    }

    private struct Failure: Error {
        let reason: String
        init(_ reason: String) { self.reason = reason }
    }
}
