import Foundation

/// A file's creation date, modification date and Date Added (#256), to the nanosecond, as "Keep
/// file dates and tags" keeps them: the scrunch command reads them from the original and gives
/// them to the file it writes, since the sandbox does not let the app set them through a handle.
/// Finder **Tags** are extended attributes, which the command copies with the file's others.
struct FileDates {
    var created: timespec
    var modified: timespec
    var added: timespec?

    /// The dates of the file at `path`; nil when it cannot be read. Without `followingLink`, the
    /// dates of a link at `path` itself, not of the file it leads to.
    init?(of path: String, followingLink: Bool = true) {
        var info = stat()
        guard (followingLink ? stat(path, &info) : lstat(path, &info)) == 0 else { return nil }
        created = info.st_birthtimespec
        modified = info.st_mtimespec
        added = Self.read(ATTR_CMN_ADDEDTIME, of: path)
    }

    /// Gives the file at `path` these dates, each on its own: one that cannot be set is skipped.
    /// Date Added only with `dateAdded`, where the file system lets it be set. The modification
    /// date goes first: a creation date after it would move it.
    func apply(to path: String, dateAdded: Bool) {
        Self.write(ATTR_CMN_MODTIME, modified, to: path)
        Self.write(ATTR_CMN_CRTIME, created, to: path)
        if dateAdded, let added { Self.write(ATTR_CMN_ADDEDTIME, added, to: path) }
    }

    private static func list(_ attribute: Int32) -> attrlist {
        attrlist(
            bitmapcount: u_short(ATTR_BIT_MAP_COUNT), reserved: 0, commonattr: attrgroup_t(bitPattern: attribute),
            volattr: 0, dirattr: 0, fileattr: 0, forkattr: 0
        )
    }

    /// One date of the file, never through a link at `path`.
    private static func read(_ attribute: Int32, of path: String) -> timespec? {
        var list = list(attribute)
        // The buffer's length, then the date.
        var buffer = [UInt8](repeating: 0, count: MemoryLayout<UInt32>.size + MemoryLayout<timespec>.size)
        guard getattrlist(path, &list, &buffer, buffer.count, UInt32(FSOPT_NOFOLLOW)) == 0 else { return nil }
        return buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: MemoryLayout<UInt32>.size, as: timespec.self) }
    }

    private static func write(_ attribute: Int32, _ date: timespec, to path: String) {
        var list = list(attribute)
        var date = date
        _ = setattrlist(path, &list, &date, MemoryLayout<timespec>.size, UInt32(FSOPT_NOFOLLOW))
    }
}
