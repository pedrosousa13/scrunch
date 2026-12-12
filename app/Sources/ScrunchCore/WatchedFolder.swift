import Foundation

/// A **Watched folder** (#108) as Settings keeps it: its app-scoped bookmark, and its own preset
/// and output format (#144). Nil is Default: the folder follows Settings for that choice.
public struct WatchedFolder: Equatable, Sendable {
    public var bookmark: Data
    public var preset: QualityPreset?
    public var format: OutputFormat?

    public init(bookmark: Data, preset: QualityPreset? = nil, format: OutputFormat? = nil) {
        self.bookmark = bookmark
        self.preset = preset
        self.format = format
    }
}

extension WatchedFolder {
    /// New files of the watched folders, grouped by the folder each is directly in, with that
    /// folder's choices (#144), in the order first seen. `folders` holds each watched folder found,
    /// at its location. A file in none of them is in a group with no folder: it follows Settings.
    public static func group(
        _ files: [URL], in folders: [(url: URL, folder: WatchedFolder)]
    ) -> [(folder: WatchedFolder?, files: [URL])] {
        let byPath = Dictionary(folders.map { (path($0.url), $0.folder) }, uniquingKeysWith: { first, _ in first })
        var groups: [(folder: WatchedFolder?, files: [URL])] = []
        for file in files {
            let folder = byPath[path(file.deletingLastPathComponent())]
            if let index = groups.firstIndex(where: { $0.folder == folder }) {
                groups[index].files.append(file)
            } else {
                groups.append((folder, [file]))
            }
        }
        return groups
    }

    /// The key a folder is found by: its standardized path, the same with or without a trailing
    /// slash.
    private static func path(_ url: URL) -> String {
        (url.standardizedFileURL.path(percentEncoded: false) as NSString).standardizingPath
    }
}
