import Foundation

/// Lifetime totals since the user installed Scrunch, or since the last reset, stored in
/// `UserDefaults`. Only two counts: never an app name, a file name or image data (privacy
/// rule in docs/design/README.md).
public struct Statistics: @unchecked Sendable {
    private static let imagesOptimizedKey = "statistics.imagesOptimized"
    private static let bytesSavedKey = "statistics.bytesSaved"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var imagesOptimized: Int { defaults.integer(forKey: Self.imagesOptimizedKey) }
    public var bytesSaved: Int { defaults.integer(forKey: Self.bytesSavedKey) }

    /// Counts a run that shrank the clipboard image, from the hotkey or automatic mode, and each
    /// file of several copied files that it shrank (#73). Other outcomes count nothing.
    public func record(_ outcome: ClipboardOutcome) {
        let (images, before, after) = switch outcome {
        case let .replaced(before, after, _, _, _): (1, before, after)
        case let .filesReplaced(shrunk, _, before, after): (shrunk, before, after)
        default: (0, 0, 0)
        }
        guard images > 0 else { return }
        defaults.set(imagesOptimized + images, forKey: Self.imagesOptimizedKey)
        defaults.set(bytesSaved + before - after, forKey: Self.bytesSavedKey)
    }

    /// The words after the image count: "1 image optimized", "12 images optimized".
    public static func imagesOptimizedLabel(_ count: Int) -> String {
        count == 1 ? "image optimized" : "images optimized"
    }

    /// Settings > General > Reset: both totals back to zero.
    public func reset() {
        defaults.removeObject(forKey: Self.imagesOptimizedKey)
        defaults.removeObject(forKey: Self.bytesSavedKey)
    }
}
