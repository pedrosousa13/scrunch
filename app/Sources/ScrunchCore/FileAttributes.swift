import Foundation

/// A user file's Finder **Tags**, creation date, modification date and Date Added (#110), captured
/// before Scrunch writes the file and applied after, so the written file keeps them. These are
/// file system attributes, not image **Metadata**: the **Metadata policy** does not decide them,
/// and applying them never brings back metadata it removed.
public struct FileAttributes: Equatable, Sendable {
    public var tags: [String]
    public var creationDate: Date?
    public var modificationDate: Date?
    public var dateAdded: Date?

    /// The attributes of `file`; nil when they cannot be read.
    public static func capture(_ file: URL) -> FileAttributes? {
        var file = file
        file.removeAllCachedResourceValues()
        guard let values = try? file.resourceValues(forKeys: [
            .tagNamesKey, .creationDateKey, .contentModificationDateKey, .addedToDirectoryDateKey,
        ]) else { return nil }
        return FileAttributes(
            tags: values.tagNames ?? [], creationDate: values.creationDate,
            modificationDate: values.contentModificationDate, dateAdded: values.addedToDirectoryDate
        )
    }

    /// Gives `file` these attributes, each on its own: one that cannot be set is skipped, with no
    /// error. Date Added is set where the file system lets Scrunch set it.
    public func apply(to file: URL) {
        var file = file
        var tagValues = URLResourceValues()
        tagValues.tagNames = tags
        try? file.setResourceValues(tagValues)
        if let creationDate {
            var values = URLResourceValues()
            values.creationDate = creationDate
            try? file.setResourceValues(values)
        }
        if let modificationDate {
            var values = URLResourceValues()
            values.contentModificationDate = modificationDate
            try? file.setResourceValues(values)
        }
        if let dateAdded { Self.setDateAdded(dateAdded, of: file) }
    }

    /// `URLResourceValues` cannot set Date Added; `setattrlist` can, on APFS and HFS+.
    private static func setDateAdded(_ date: Date, of file: URL) {
        var list = attrlist(
            bitmapcount: u_short(ATTR_BIT_MAP_COUNT), reserved: 0, commonattr: attrgroup_t(bitPattern: ATTR_CMN_ADDEDTIME),
            volattr: 0, dirattr: 0, fileattr: 0, forkattr: 0
        )
        let seconds = date.timeIntervalSince1970.rounded(.down)
        var time = timespec(tv_sec: Int(seconds), tv_nsec: Int((date.timeIntervalSince1970 - seconds) * 1_000_000_000))
        _ = setattrlist(file.path(percentEncoded: false), &list, &time, MemoryLayout<timespec>.size, 0)
    }
}
