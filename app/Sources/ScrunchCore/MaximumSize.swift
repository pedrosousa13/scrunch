import Foundation

/// Settings > Quality > Maximum size (#119): the longest side, in pixels, of every image Scrunch
/// shrinks. An image larger than it is resized so its longest side is this, its aspect ratio
/// kept; one at or under it keeps its size. Off (no `MaximumSize`) unless the user chose one.
public enum MaximumSize: Int, CaseIterable, Sendable {
    case pixels1280 = 1280
    case pixels1920 = 1920
    case pixels2560 = 2560
    case pixels3840 = 3840

    /// The longest side an image may have, in pixels.
    public var longestSide: Int { rawValue }

    /// "2560 px".
    public var title: String { "\(rawValue) px" }
}
