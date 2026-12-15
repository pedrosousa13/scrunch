import Foundation

/// Adds a **Watched folder** (#108) with a folder picker: Settings' "Add…", and "Watch Screenshots
/// Folder…" in Settings and onboarding (#124). Scrunch never reads where screenshots are saved
/// (ADR-0001, 2026-12-06): the picker opens at the Desktop, where they go unless the user moved
/// them, and only the folder the user confirms is watched. `pick` shows the picker; in the app,
/// an open panel.
public struct WatchedFolderPicker {
    /// What the picker shows: the folder it opens at, and its message.
    public struct Request: Equatable, Sendable {
        /// Which button asked.
        public enum Kind: Equatable, Sendable {
            /// Settings' "Add…".
            case add
            /// "Watch Screenshots Folder…".
            case screenshots
        }

        public var kind: Kind
        public var directory: URL
        public var message: String

        /// The request `kind` makes, for the user whose home folder is `home`.
        public init(_ kind: Kind, home: URL) {
            switch kind {
            case .add: self = .add(home: home)
            case .screenshots: self = .screenshots(home: home)
            }
        }

        private init(kind: Kind, directory: URL, message: String) {
            self.kind = kind
            self.directory = directory
            self.message = message
        }

        /// Settings' "Add…": at the Desktop.
        public static func add(home: URL) -> Request {
            Request(
                kind: .add, directory: desktop(home),
                message: "\(WatchedFolders.newFiles) in this folder shrink in place. The originals are backed up."
            )
        }

        /// "Watch Screenshots Folder…" (#124): at the Desktop, so the user only confirms it.
        public static func screenshots(home: URL) -> Request {
            Request(
                kind: .screenshots, directory: desktop(home),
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

    /// The watched folder onboarding's Screenshots row shows as watched (#124): `picked`, the
    /// folder last confirmed through "Watch Screenshots Folder…", or else the Desktop, whichever
    /// is in `watching` first; nil when neither is, so an unrelated watched folder is never shown.
    public static func screenshotsFolder(in watching: [URL], picked: URL?, home: URL) -> URL? {
        let wanted = [picked, Request.screenshots(home: home).directory].compactMap { $0?.standardizedFileURL }
        return wanted.lazy.compactMap { folder in watching.first { $0.standardizedFileURL == folder } }.first
    }
}
