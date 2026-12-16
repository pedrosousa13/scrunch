import Foundation
import ScrunchServiceProtocol

/// What `scrunch restore` (#256) did with each file, in the order given, or why it could do
/// nothing. Printed as JSON, in the shape of the shrink's (`ShrinkResponse`).
public struct RestoreResponse: Codable, Equatable, Sendable {
    public var files: [RestoreFileResult]
    public var error: String?

    public init(files: [RestoreFileResult] = [], error: String? = nil) {
        self.files = files
        self.error = error
    }

    /// A file failed, or nothing could be done. A file restored as a new file is no failure, nor
    /// is a file restored with a `reason`, which is a warning.
    public var failed: Bool {
        error != nil || files.contains { $0.status == .failed }
    }

    /// The JSON the command prints: keys sorted, indented, slashes as they are.
    public func json() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)) ?? Data()
    }
}

/// What happened to one file `scrunch restore` was given.
public struct RestoreFileResult: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        /// The original is back under its own name, in place of the file the command left.
        case restored
        /// The file changed since the command left it, or is gone: it is as it is, and the
        /// original is a new file beside it, `output`.
        case restoredAsNewFile
        /// Nothing was written; `reason` says why.
        case failed
    }

    public var status: Status
    /// The path given.
    public var input: String
    /// The original's path: the file restored, or the new file.
    public var output: String?
    /// Why nothing was written, for a file that failed. For a file restored after a format
    /// change, why the new file is still there: it could not be removed.
    public var reason: String?

    public init(status: Status, input: String, output: String? = nil, reason: String? = nil) {
        self.status = status
        self.input = input
        self.output = output
        self.reason = reason
    }
}

extension CommandLineTool {
    /// `scrunch restore` (#256): puts back the newest backup of each file in `paths`, with no app.
    /// The original goes back in place only while the file is as the command left it (same size,
    /// modification date and hash); after a format change, under its own name, and the new file
    /// goes. Otherwise, a link at the path included, the original is written beside it as a new
    /// file, never over a file, and the file stays as it is. Once the original is written, the
    /// backup is deleted.
    static func restore(_ paths: [String], currentDirectory: URL, backups: CommandBackupStore) -> RestoreResponse {
        RestoreResponse(files: paths.map { path in
            let path = URL(filePath: path, relativeTo: currentDirectory).standardizedFileURL.path(percentEncoded: false)
            guard let id = backups.newest(for: path), let record = backups.record(of: id) else {
                return RestoreFileResult(status: .failed, input: path, reason: "no backup")
            }
            let result = restore(record, from: backups.originalURL(of: id).path(percentEncoded: false), asLeft: backups.isAsLeft(id))
            switch result {
            case let .success((output, inPlace, warning)):
                backups.delete(id)
                return RestoreFileResult(
                    status: inPlace ? .restored : .restoredAsNewFile, input: path, output: output, reason: warning
                )
            case let .failure(failure):
                return RestoreFileResult(status: .failed, input: path, reason: failure.reason)
            }
        })
    }

    /// Writes the original at `original` back for `record`: the original's path, whether it went
    /// back in place, and, after a format change, why the new file is still there.
    private static func restore(
        _ record: CommandBackupStore.Record, from original: String, asLeft: Bool
    ) -> Result<(String, Bool, String?), Failure> {
        // A link at the path now is never followed: the file changed.
        if asLeft, record.newName == nil, !isLink(record.path) {
            if let failure = putBack(original, over: record.path) { return .failure(failure) }
            return .success((record.path, true, nil))
        }
        let folder = (record.path as NSString).deletingLastPathComponent
        // A format change: the original under its own name, then the new file goes. When the name
        // is taken, the new file stays and the original is a new file beside it.
        let written = copyUnderFreeName(original, named: record.name, in: folder)
        guard case let .success(path) = written else { return written.map { ($0, false, nil) } }
        if asLeft, path == record.path {
            if unlink(record.currentPath) != 0 {
                let error = errno
                if error != ENOENT {
                    let name = (record.currentPath as NSString).lastPathComponent
                    return .success((path, true, "could not remove \(name): \(String(cString: strerror(error)))"))
                }
            }
            return .success((path, true, nil))
        }
        return .success((path, false, nil))
    }

    /// Puts the original at `original` back over the file at `path` at once: writes it into a new
    /// hidden file beside it, which takes the file's permissions, extended attributes but the
    /// **Shrunk mark**, which no longer matches, creation date and Date Added, then renames it
    /// over the file. A rename never follows a link, nor does reading what the file has.
    /// When the attributes cannot be copied, the new file still takes the file's permissions.
    /// `copy` writes the bytes of one descriptor into another; `copyAttributes` copies the
    /// permissions and extended attributes of one path to another. The reason when it cannot;
    /// the file is then as it was.
    static func putBack(
        _ original: String, over path: String,
        copy: (Int32, Int32) -> Int32 = { fcopyfile($0, $1, nil, copyfile_flags_t(COPYFILE_DATA)) },
        copyAttributes: (String, String) -> Int32 = {
            copyfile($0, $1, nil, copyfile_flags_t(COPYFILE_SECURITY | COPYFILE_XATTR | COPYFILE_NOFOLLOW_SRC))
        }
    ) -> Failure? {
        func failure() -> Failure { Failure("could not write the original: \(String(cString: strerror(errno)))") }
        let source = open(original, O_RDONLY | O_CLOEXEC)
        guard source >= 0 else { return failure() }
        defer { close(source) }
        var template = Array("\((path as NSString).deletingLastPathComponent)/.\((path as NSString).lastPathComponent).scrunch-XXXXXX".utf8CString)
        let descriptor = mkostemp(&template, O_CLOEXEC)
        guard descriptor >= 0 else { return failure() }
        let temporary = String(cString: template)
        let copied = copy(source, descriptor) == 0 ? nil : failure()
        close(descriptor)
        if let copied {
            unlink(temporary)
            return copied
        }
        var info = stat()
        if copyAttributes(path, temporary) != 0, lstat(path, &info) == 0 {
            // At least the permissions: never those of the new hidden file.
            chmod(temporary, info.st_mode & 0o7777)
        }
        ShrunkMark.unmark(URL(filePath: temporary))
        if var dates = FileDates(of: path, followingLink: false), let own = FileDates(of: temporary) {
            dates.modified = own.modified
            dates.apply(to: temporary, dateAdded: true)
        }
        guard rename(temporary, path) == 0 else {
            let failure = failure()
            unlink(temporary)
            return failure
        }
        return nil
    }

    /// Whether `path` is a symbolic link.
    private static func isLink(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK
    }

    /// Copies the file at `source` to a new file `name` in `folder`, with its attributes, or, when
    /// that is taken, under the next free name (`FreeFileName`). Never over a file.
    private static func copyUnderFreeName(_ source: String, named name: String, in folder: String) -> Result<String, Failure> {
        // A clone where the disk can; fails when anything is at the path.
        let written = FreeFileName.first(for: name, in: folder) { path in
            copyfile(source, path, nil, copyfile_flags_t(COPYFILE_CLONE)) == 0 ? path : nil
        }
        guard let written else { return .failure(Failure("could not write the original: \(String(cString: strerror(errno)))")) }
        return .success(written)
    }
}
