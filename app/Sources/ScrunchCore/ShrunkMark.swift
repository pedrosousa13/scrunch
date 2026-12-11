import Foundation

/// The **Shrunk mark** (#115): an extended attribute Scrunch puts on each file it writes, a
/// **User file** in place, a new file in the **Output folder** or the shrunk copy of a file
/// copied to the clipboard. Its value is the file's size and modification date, to the
/// nanosecond, right after the write, so a file the user edited since no longer matches. It is a
/// file system attribute, not image **Metadata**: it holds no name, path, app or user data.
/// Reading it reads none of the file's bytes (ADR-0002: under 1 ms).
public enum ShrunkMark {
    /// The extended attribute's name.
    public static let name = "me.pedrosousa.scrunch.shrunk"

    /// The attribute on an original that Restore put back under its own name, beside the file
    /// Scrunch had converted (#159). Same value as the mark. It is not the Shrunk mark: the file
    /// is not one Scrunch shrank, so a drop shrinks it. Only a watched folder reads it, so that
    /// the original's return is not a new file there to shrink and convert again.
    public static let restoredName = "me.pedrosousa.scrunch.restored"

    /// Marks `file` as it is now. A file that cannot be marked stays unmarked, with no error.
    public static func mark(_ file: URL) {
        set(name, on: file)
    }

    /// Whether `file` has the mark and is still the size and modification date it records.
    public static func isMarked(_ file: URL) -> Bool {
        has(name, file)
    }

    /// Marks the open file as it is now: a file that came as a handle (#141), with no path.
    public static func mark(_ handle: FileHandle) {
        let descriptor = handle.fileDescriptor
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return }
        let value = Array(stamp(of: info).utf8)
        _ = fsetxattr(descriptor, name, value, value.count, 0, 0)
    }

    /// Whether the open file has the mark and is still the size and modification date it records.
    public static func isMarked(_ handle: FileHandle) -> Bool {
        let descriptor = handle.fileDescriptor
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return false }
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = fgetxattr(descriptor, name, &buffer, buffer.count, 0, 0)
        guard count > 0 else { return false }
        return String(decoding: buffer[..<count], as: UTF8.self) == stamp(of: info)
    }

    /// Notes that Restore put `file` back as it is now (`restoredName`).
    public static func markRestored(_ file: URL) {
        set(restoredName, on: file)
    }

    /// Whether Restore put `file` back and it is still the size and modification date recorded.
    public static func isRestored(_ file: URL) -> Bool {
        has(restoredName, file)
    }

    private static func set(_ attribute: String, on file: URL) {
        guard let stamp = stamp(of: file) else { return }
        let value = Array(stamp.utf8)
        _ = file.withUnsafeFileSystemRepresentation { path in
            path.map { setxattr($0, attribute, value, value.count, 0, 0) }
        }
    }

    private static func has(_ attribute: String, _ file: URL) -> Bool {
        guard let stamp = stamp(of: file) else { return false }
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = file.withUnsafeFileSystemRepresentation { path in
            path.map { getxattr($0, attribute, &buffer, buffer.count, 0, 0) } ?? -1
        }
        guard count > 0 else { return false }
        return String(decoding: buffer[..<count], as: UTF8.self) == stamp
    }

    /// Removes the mark from `file`, when it has one.
    public static func unmark(_ file: URL) {
        _ = file.withUnsafeFileSystemRepresentation { path in
            path.map { removexattr($0, name, 0) }
        }
    }

    /// The file's size and modification date to the nanosecond; nil when it cannot be read.
    private static func stamp(of file: URL) -> String? {
        var info = stat()
        let found = file.withUnsafeFileSystemRepresentation { path in
            path.map { stat($0, &info) == 0 } ?? false
        }
        guard found else { return nil }
        return stamp(of: info)
    }

    private static func stamp(of info: stat) -> String {
        "\(info.st_size) \(info.st_mtimespec.tv_sec) \(info.st_mtimespec.tv_nsec)"
    }
}
