import Foundation

/// Settings > General > Save shrunk files (#109): where a shrunk user file goes.
public enum ShrunkFileDestination: Equatable, Sendable {
    /// Over the file itself, after a backup of its original (#103, #105). The default.
    case inPlace
    /// A new file under the original's name in the folder the user chose; the original is not
    /// touched. `bookmark` is an app-scoped security-scoped bookmark to that folder.
    case folder(bookmark: Data)
}
