import Foundation

/// Settings > General > Save shrunk files (#109): where a shrunk user file goes.
public enum ShrunkFileDestination: Equatable, Sendable {
    /// Over the file itself, after a backup of its original (#103, #105). The default.
    case inPlace
    /// A new file under the original's name in the folder the user chose; the original is not
    /// touched. `bookmark` is an app-scoped security-scoped bookmark to that folder.
    case folder(bookmark: Data)
}

extension ShrunkFileDestination {
    /// Where a drop on the drop zone or the menu bar icon saves (#209): where `setting` says, or
    /// with ⌘ held at the drop, the other destination. With no `outputFolder`, the folder the user
    /// last chose and the app found, ⌘ changes nothing for a setting in place, and nothing is
    /// asked. The setting itself does not change.
    public static func ofDrop(setting: Self, commandHeld: Bool, outputFolder: Data?) -> Self {
        guard commandHeld else { return setting }
        switch setting {
        case .folder: return .inPlace
        case .inPlace: return outputFolder.map { .folder(bookmark: $0) } ?? .inPlace
        }
    }
}
