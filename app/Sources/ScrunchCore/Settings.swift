import Foundation

/// User preferences, stored in `UserDefaults`.
public struct Settings {
    private static let automaticModeKey = "automaticMode"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Whether new clipboard images are optimized without the hotkey. On unless the user paused it.
    public var automaticMode: Bool {
        get { defaults.object(forKey: Self.automaticModeKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.automaticModeKey) }
    }
}
