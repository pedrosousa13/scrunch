import Foundation

/// The output folder chosen in Settings (#109), found from its bookmark: what a drop checks
/// before it writes, and what Settings shows.
public enum OutputFolder {
    public struct Found: Equatable, Sendable {
        public let url: URL
        /// The name Finder shows for the folder.
        public let name: String
        /// A new bookmark to the folder, made because the given one was stale; keep it in place
        /// of the old one. Nil when the given bookmark is current, or a new one could not be made.
        public let refreshedBookmark: Data?
    }

    /// The warning row Settings shows when the folder cannot be found.
    public static let notFoundNotice = WarningNotice(
        title: "Output folder not found",
        detail: "Shrunk files are skipped. Choose the folder again, or save in place."
    )

    /// The warning row while files are saved in place (#209): only ⌘ while dropping uses the
    /// folder.
    public static let notFoundInPlaceNotice = WarningNotice(
        title: "Output folder not found",
        detail: "Holding ⌘ while dropping shrinks in place. Choose the folder again."
    )

    /// The folder `bookmark` points to; nil when the bookmark does not resolve, or the folder is
    /// gone or in the Trash. A stale bookmark that still resolves finds the folder, with a new
    /// bookmark to keep.
    public static func find(_ bookmark: Data, access: any BackupFileAccess = SecurityScopedFileAccess()) -> Found? {
        guard let (url, isStale) = access.resolveAllowingStale(bookmark), !isInTrash(url) else { return nil }
        return access.withAccess(to: url) {
            var isFolder: ObjCBool = false
            let path = url.path(percentEncoded: false)
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue else { return nil }
            let refreshed = isStale ? try? access.bookmark(for: url) : nil
            return Found(url: url, name: FileManager.default.displayName(atPath: path), refreshedBookmark: refreshed)
        }
    }

    /// The URL is in a Trash: the home folder's `.Trash`, or a volume's `.Trashes`. A folder
    /// moved to the Trash still resolves from its bookmark, but counts as not found.
    public static func isInTrash(_ url: URL) -> Bool {
        url.standardizedFileURL.pathComponents.contains { $0 == ".Trash" || $0 == ".Trashes" }
    }
}
