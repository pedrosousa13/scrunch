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
