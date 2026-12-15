import Foundation

/// Adds a **Watched folder** (#108) with a folder picker: Settings' "Add…", and "Watch Screenshots
/// Folder…" in Settings and onboarding (#124). Scrunch never reads where screenshots are saved
/// (ADR-0001, 2026-12-06): the picker opens at the Desktop, where they go unless the user moved
/// them, and only the folder the user confirms is watched. `pick` shows the picker; in the app,
/// an open panel.
public struct WatchedFolderPicker {
    /// What the picker shows: the folder it opens at, and its message.
    public struct Request: Equatable, Sendable {
        public var directory: URL
        public var message: String

        /// Settings' "Add…": at the Desktop.
        public static func add(home: URL) -> Request {
            Request(
                directory: desktop(home),
                message: "New PNG, JPEG, HEIC, WebP, AVIF, TIFF and GIF images, WAV, AIFF and FLAC sounds, and MOV videos in this folder shrink in place. The originals are backed up."
            )
        }

        /// "Watch Screenshots Folder…" (#124): at the Desktop, so the user only confirms it.
        public static func screenshots(home: URL) -> Request {
            Request(
                directory: desktop(home),
                message: "Choose the folder your screenshots and screen recordings are saved in: the Desktop, unless you changed it. New ones shrink in place. The originals are backed up."
            )
        }

        /// The user's real Desktop: `home` is their home folder, not the sandbox container.
        private static func desktop(_ home: URL) -> URL {
            home.appending(path: "Desktop", directoryHint: .isDirectory)
        }
    }

    private let pick: (Request) -> URL?
    private let bookmark: (URL) -> Data?

    /// - Parameters:
    ///   - pick: shows the picker; the folder the user confirmed, nil on Cancel.
    ///   - bookmark: the folder's app-scoped bookmark; nil when it cannot be made.
    public init(pick: @escaping (Request) -> URL?, bookmark: @escaping (URL) -> Data?) {
        self.pick = pick
        self.bookmark = bookmark
    }

    /// Shows `request`, and returns `folders` with the confirmed folder added at Default. Nil when
    /// nothing changes: Cancel, a folder in `watching` (the watched folders found), or no
    /// bookmark.
    public func add(_ request: Request, to folders: [WatchedFolder], watching: [URL]) -> [WatchedFolder]? {
        guard let url = pick(request),
              !watching.map(\.standardizedFileURL).contains(url.standardizedFileURL),
              let bookmark = bookmark(url) else { return nil }
        return folders + [WatchedFolder(bookmark: bookmark)]
    }
}
