import Foundation
import ScrunchDecoderProtocol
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
/// originals, and the files in the output folder; and the backups made for files whose result is
/// not yet in place (#256). The command's SIGINT and SIGTERM handler removes them, so Ctrl-C or
/// kill leaves no `.name.scrunch-XXXXXX` and no backup of a file left as it was. Thread safe.
public final class RunCleanup: @unchecked Sendable {
    /// The command's own.
    public static let shared = RunCleanup()
    private let lock = NSLock()
    private var paths: Set<String> = []
    private var backups: [CommandBackupStore.ID: CommandBackupStore] = [:]
    /// Called just before a run replaces or removes an original, for a test to stand in for a
    /// signal at that point.
    let willRemoveOriginal: @Sendable (RunCleanup) -> Void

    public init() {
        willRemoveOriginal = { _ in }
    }

    init(willRemoveOriginal: @escaping @Sendable (RunCleanup) -> Void) {
        self.willRemoveOriginal = willRemoveOriginal
    }

    func add(_ path: String) {
        lock.withLock { _ = paths.insert(path) }
    }

    /// `path` is a result now, or deleted: a signal leaves it.
    func remove(_ path: String) {
        lock.withLock { _ = paths.remove(path) }
    }

    /// The backup `id` in `store` is of a file whose result is not yet in place: a signal deletes
    /// it.
    func addBackup(_ id: CommandBackupStore.ID, in store: CommandBackupStore) {
        lock.withLock { backups[id] = store }
    }

    /// The file's result is in place, or the backup is deleted: a signal leaves it.
    func removeBackup(_ id: CommandBackupStore.ID) {
        lock.withLock { _ = backups.removeValue(forKey: id) }
    }

    /// Deletes each new file not yet a result, and each backup of a file whose result is not yet
    /// in place.
    public func removeAll() {
        let (all, backups) = lock.withLock {
            defer { (paths, backups) = ([], [:]) }
            return (paths, backups)
        }
        for path in all {
            unlink(path)
        }
        for (id, store) in backups {
            store.delete(id)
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
        var file: ShrinkRequest.File
        /// The backup made of the original in the command's own folder (#256), in place only.
        var backup: CommandBackupStore.ID?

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

    /// - Parameters:
    ///   - cleanup: where the run keeps its new files and backups until they are results, for the
    ///     signal handler.
    ///   - backups: where the command backs up each file it shrinks in place (#256), and where
    ///     `scrunch restore` finds them; nil keeps no backup, and refuses a format change in place.
    public static func run(
        _ arguments: [String], currentDirectory: URL, connection: any ShrinkServiceConnection,
        cleanup: RunCleanup = .shared, backups: CommandBackupStore? = nil
    ) async -> Output {
        let shrink: CommandLineArguments.Shrink
        switch CommandLineArguments.parse(arguments) {
        case .success(.help):
            return Output(standardOutput: CommandLineArguments.help + "\n", status: 0)
        case let .success(.restore(files)):
            guard let backups else { return restoreOutput(RestoreResponse(error: "this scrunch keeps no backups"), status: 1) }
            let response = restore(files, currentDirectory: currentDirectory, backups: backups)
            return restoreOutput(response, status: response.failed ? 1 : 0)
        // The command serves MCP itself (`MCPServer`), and never gets here with it.
        case .success(.mcp):
            return output(ShrinkResponse(error: "scrunch mcp runs the MCP server, which shrinks no file itself"), status: 2)
        case let .failure(error):
            return output(ShrinkResponse(error: "\(error.message); see scrunch --help"), status: 2)
        case let .success(.shrink(arguments)):
            shrink = arguments
        }
        let response = await self.shrink(
            shrink, currentDirectory: currentDirectory, connection: connection, cleanup: cleanup, backups: backups
        )
        return output(response, status: response.failed ? 1 : 0)
    }

    /// Runs `shrink` as the scrunch command does, for `client`: opens each file, backs up each one
    /// it shrinks in place into `backups` (#256), sends the handles to the app, and puts each new
    /// file in place, under the extension of its format. Then prunes the backups History no longer
    /// uses. What happened to each file, or why nothing could be done. The MCP server (#146), a
    /// `client`, keeps no backups.
    static func shrink(
        _ shrink: CommandLineArguments.Shrink, client: ShrinkRequest.Client? = nil, currentDirectory: URL,
        connection: any ShrinkServiceConnection, cleanup: RunCleanup, backups: CommandBackupStore? = nil
    ) async -> ShrinkResponse {
        let backups = client == nil ? backups : nil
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
            switch open(path, into: folder, as: shrink.format, handles: &handles, cleanup: cleanup) {
            case var .success(file):
                // The original as it is now, before the app answers: in place only, as the file
                // in the output folder is a new one and the original is never changed.
                if let backups, let inPlace = file.inPlace {
                    do {
                        let id = try backups.backUp(inPlace.target)
                        cleanup.addBackup(id, in: backups)
                        file.backup = id
                        file.file.backup = id
                        file.file.path = backups.record(of: id)?.path
                    } catch {
                        removeNewFiles([file], cleanup)
                        results[results.count - 1].reason = (error as? CommandBackupStore.Failure)?.reason ?? "could not back up the file"
                        continue
                    }
                }
                opened.append((results.count - 1, file))
            case let .failure(failure): results[results.count - 1].reason = failure.reason
            }
        }
        if !opened.isEmpty {
            // The command names a file in another format only with a backup of the original (#256).
            let request = ShrinkRequest(
                preset: shrink.preset, files: opened.map(\.1.file), client: client, format: shrink.format, resize: shrink.resize,
                acceptsFormatChange: backups != nil ? true : nil
            )
            let response: ShrinkResponse
            do {
                response = try await connection.shrink(request, handles: handles)
            } catch {
                removeNewFiles(opened.map(\.1), cleanup, backups)
                return ShrinkResponse(error: ShrinkServiceFailure.message(of: error))
            }
            guard response.error == nil, response.files.count == opened.count else {
                removeNewFiles(opened.map(\.1), cleanup, backups)
                return ShrinkResponse(error: response.error ?? "Scrunch answered for the wrong files")
            }
            let keepsDates = response.keepsFileDatesAndTags ?? false
            for ((index, file), var result) in zip(opened, response.files) {
                result.input = file.path
                if [.shrunk, .converted, .resized].contains(result.status) {
                    result = finish(file, result, keepsDates: keepsDates, backups, cleanup)
                } else {
                    removeNewFiles([file], cleanup, backups)
                }
                results[index] = result
            }
            // Only the backups History uses, and any run's in progress, this one's included, stay.
            if let backups, let used = try? await connection.backupsInUse() {
                backups.prune(keeping: used)
            }
        }
        return ShrinkResponse(files: results)
    }

    private static func output(_ response: ShrinkResponse, status: Int32) -> Output {
        Output(standardOutput: String(decoding: response.json(), as: UTF8.self) + "\n", status: status)
    }

    private static func restoreOutput(_ response: RestoreResponse, status: Int32) -> Output {
        Output(standardOutput: String(decoding: response.json(), as: UTF8.self) + "\n", status: status)
    }

    /// A shrunk file's result, once its new file is checked: in place, renamed over the original
    /// (`replace`), or, in another format (#256), beside it under the format's extension, never
    /// over a file, with the original removed: it is in the backup. In the output folder, the new
    /// file takes the format's extension. With `keepsDates` ("Keep file dates and tags"), the
    /// file gets the original's dates (`FileDates`). The file written gets the **Shrunk mark**
    /// last, since it records the modification date: the app cannot write it (`ShrinkRequest`).
    /// Then the backup records the file as the command left it. A file that does not end up in
    /// place leaves no backup.
    private static func finish(
        _ file: Opened, _ shrunk: ShrinkFileResult, keepsDates: Bool, _ backups: CommandBackupStore?, _ cleanup: RunCleanup
    ) -> ShrinkFileResult {
        var result = shrunk
        func failed(_ status: ShrinkFileResult.Status, _ reason: String) -> ShrinkFileResult {
            removeNewFiles([file], cleanup, backups)
            return ShrinkFileResult(status: status, input: file.path, inputSize: shrunk.inputSize, reason: reason)
        }
        // The format names the file: only a known format's extension, never a path.
        if let format = shrunk.format, ImageType(fileExtension: format) == nil {
            return failed(.failed, "Scrunch answered with an unknown format: \(format)")
        }
        /// The file written; in place, the file renamed over, not `path`: a link in it may lead
        /// elsewhere by now.
        let written: String
        var newName: String?
        if let inPlace = file.inPlace {
            let (temporary, target) = (inPlace.temporary, inPlace.target)
            var original = stat()
            guard stat(target, &original) == 0 else {
                return failed(.failed, "could not find the file: \(String(cString: strerror(errno)))")
            }
            // Never a shrink that is not smaller over the original, whatever the answer says. A
            // resize (#146) was asked for, whatever its size.
            var new = stat()
            guard stat(temporary, &new) == 0, shrunk.status != .shrunk || new.st_size < original.st_size else {
                return failed(.unchanged, "not smaller")
            }
            let dates = keepsDates ? FileDates(of: target) : nil
            let folder = (target as NSString).deletingLastPathComponent
            let name = shrunk.format.map { "\(((target as NSString).lastPathComponent as NSString).deletingPathExtension).\($0)" }
            if let name, name != (target as NSString).lastPathComponent {
                guard file.backup != nil else { return failed(.failed, "could not back up the file") }
                copyAttributes(of: target, to: temporary)
                switch rename(temporary, toNew: name, in: folder, numbered: false) {
                case let .failure(failure): return failed(.failed, failure.reason)
                case let .success(path): written = path
                }
                cleanup.remove(temporary)
                keepBackupOnSignal(file, cleanup)
                cleanup.willRemoveOriginal(cleanup)
                guard unlink(target) == 0 else {
                    let reason = "could not remove the original: \(String(cString: strerror(errno)))"
                    unlink(written)
                    return failed(.failed, reason)
                }
                newName = name
            } else {
                keepBackupOnSignal(file, cleanup)
                cleanup.willRemoveOriginal(cleanup)
                if let failure = replace(target, with: temporary) { return failed(.failed, failure.reason) }
                written = target
            }
            dates?.apply(to: written, dateAdded: true)
        } else if let format = shrunk.format {
            let name = "\(((file.path as NSString).lastPathComponent as NSString).deletingPathExtension).\(format)"
            switch rename(file.output, toNew: name, in: (file.output as NSString).deletingLastPathComponent, numbered: true) {
            case let .failure(failure): return failed(.failed, failure.reason)
            case let .success(path): written = path
            }
            cleanup.remove(file.output)
            // A new file in the folder keeps its own Date Added, as a drop's (#110).
            if keepsDates { FileDates(of: file.path)?.apply(to: written, dateAdded: false) }
        } else {
            written = file.output
            if keepsDates { FileDates(of: file.path)?.apply(to: written, dateAdded: false) }
        }
        cleanup.remove(file.written)
        // The path given, when the file kept its name.
        result.output = file.inPlace != nil && newName == nil ? file.output : written
        ShrunkMark.mark(URL(filePath: written))
        if let backup = file.backup { backups?.recordLeft(backup, newName: newName) }
        return result
    }

    /// The original of `file` is about to be replaced or removed: from now on, a signal keeps its
    /// backup, which may be all that is left of it. A failure after this deletes the backup itself
    /// (`removeNewFiles`); a signal at worst leaves it over, and a later run prunes it.
    private static func keepBackupOnSignal(_ file: Opened, _ cleanup: RunCleanup) {
        if let backup = file.backup { cleanup.removeBackup(backup) }
    }

    /// Renames `source` to `name` in `folder`, never over a file; `numbered`: when the name is
    /// taken, with " 2", " 3" and so on before the extension, as `makeEmptyFile` names a
    /// file. The new path.
    private static func rename(_ source: String, toNew name: String, in folder: String, numbered: Bool) -> Result<String, Failure> {
        let renamed = FreeFileName.first(for: name, in: folder, tries: numbered ? 10_000 : 1) { path in
            renamex_np(source, path, UInt32(RENAME_EXCL)) == 0 ? path : nil
        }
        guard let renamed else {
            return .failure(Failure("could not save the file as \(name): \(String(cString: strerror(errno)))"))
        }
        return .success(renamed)
    }

    /// Gives `temporary` the permissions and extended attributes of `target`, such as Finder
    /// **Tags**, and keeps its own dates: copying the attributes can bring the original's dates
    /// along, which only "Keep file dates and tags" gives (`FileDates`). Best effort: a file that
    /// cannot take them still shrinks.
    private static func copyAttributes(of target: String, to temporary: String) {
        let own = FileDates(of: temporary)
        _ = copyfile(target, temporary, nil, copyfile_flags_t(COPYFILE_SECURITY | COPYFILE_XATTR))
        own?.apply(to: temporary, dateAdded: false)
    }

    /// Renames `temporary` over `target`, the resolved path (`InPlace.target`), at once, with the
    /// original's permissions and extended attributes (`copyAttributes`). The reason when it
    /// cannot.
    private static func replace(_ target: String, with temporary: String) -> Failure? {
        copyAttributes(of: target, to: temporary)
        guard Darwin.rename(temporary, target) == 0 else {
            return Failure("could not replace the file: \(String(cString: strerror(errno)))")
        }
        return nil
    }

    /// Opens `path` for reading, with a new, empty file for the result: in `folder`, or, in
    /// place, a hidden one beside the original (`InPlace.temporary`). Converted to a `format`
    /// (#146), the new file takes the format's extension, and goes beside the original when there
    /// is no `folder`: it is never renamed over it. Each handle goes in `handles`, and the new
    /// file in `cleanup`; the reason when the file cannot be opened.
    private static func open(
        _ path: String, into folder: URL?, as format: ShrinkRequest.Format?, handles: inout [FileHandle],
        cleanup: RunCleanup
    ) -> Result<Opened, Failure> {
        let input = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        guard input >= 0 else { return .failure(Failure("could not open the file: \(String(cString: strerror(errno)))")) }
        handles.append(FileHandle(fileDescriptor: input, closeOnDealloc: true))
        let inputIndex = handles.count - 1
        let name = (path as NSString).lastPathComponent
        let folder = format == nil ? folder : folder ?? URL(filePath: (path as NSString).deletingLastPathComponent)
        let made: Result<(output: String, descriptor: Int32, inPlace: Opened.InPlace?), Failure> = if let folder {
            makeEmptyFile(named: format.map { "\((name as NSString).deletingPathExtension).\($0.fileExtension)" } ?? name, in: folder)
                .map { ($0.0, $0.1, nil) }
        } else {
            temporaryFile(beside: path)
                .map { ($0.temporary, $0.descriptor, Opened.InPlace(temporary: $0.temporary, target: $0.target)) }
        }
        switch made {
        case let .success((output, descriptor, inPlace)):
            cleanup.add(output)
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
    private static func makeEmptyFile(named name: String, in folder: URL) -> Result<(String, Int32), Failure> {
        let made = FreeFileName.first(for: name, in: folder.path(percentEncoded: false)) { path -> (String, Int32)? in
            let descriptor = Darwin.open(path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o666)
            return descriptor >= 0 ? (path, descriptor) : nil
        }
        guard let made else {
            return .failure(Failure("could not make the new file in the output folder: \(String(cString: strerror(errno)))"))
        }
        return .success(made)
    }

    /// Deletes the new files made for `files`, which got no result: in the output folder, or
    /// beside the original; and their backups, in `backups` (#256): the originals stay as they
    /// were.
    private static func removeNewFiles(_ files: [Opened], _ cleanup: RunCleanup, _ backups: CommandBackupStore? = nil) {
        for file in files {
            unlink(file.written)
            cleanup.remove(file.written)
            if let backup = file.backup {
                cleanup.removeBackup(backup)
                backups?.delete(backup)
            }
        }
    }

    struct Failure: Error {
        let reason: String
        init(_ reason: String) { self.reason = reason }
    }
}
