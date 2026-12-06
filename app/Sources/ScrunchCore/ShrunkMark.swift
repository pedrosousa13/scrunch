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

    /// Marks `file` as it is now. A file that cannot be marked stays unmarked, with no error.
    public static func mark(_ file: URL) {
        guard let stamp = stamp(of: file) else { return }
        let value = Array(stamp.utf8)
        _ = file.withUnsafeFileSystemRepresentation { path in
            path.map { setxattr($0, name, value, value.count, 0, 0) }
        }
    }

    /// Whether `file` has the mark and is still the size and modification date it records.
    public static func isMarked(_ file: URL) -> Bool {
        guard let stamp = stamp(of: file) else { return false }
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = file.withUnsafeFileSystemRepresentation { path in
            path.map { getxattr($0, name, &buffer, buffer.count, 0, 0) } ?? -1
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
        return "\(info.st_size) \(info.st_mtimespec.tv_sec) \(info.st_mtimespec.tv_nsec)"
    }
}
