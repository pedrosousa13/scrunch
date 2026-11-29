import Foundation

/// User preferences, stored in `UserDefaults`. Sendable because `UserDefaults` is thread-safe,
/// so a run off the main actor can read the current preset.
public struct Settings: @unchecked Sendable {
    private static let automaticModeKey = "automaticMode"
    private static let qualityKey = "quality"
    private static let pasteTargetFormatsKey = "pasteTargetFormats"
    private static let appRulesKey = "appRules"
    private static let showResultCapsuleKey = "showResultCapsule"
    private static let hotkeyKey = "hotkey"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Whether new clipboard images are optimized without the hotkey. On unless the user paused it.
    public var automaticMode: Bool {
        get { defaults.object(forKey: Self.automaticModeKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.automaticModeKey) }
    }

    /// The quality preset every optimization uses. Balanced unless the user chose another.
    public var quality: QualityPreset {
        get { defaults.string(forKey: Self.qualityKey).flatMap(QualityPreset.init) ?? .balanced }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Self.qualityKey) }
    }

    /// "Give each app the best format it accepts": promise every format, made for the app
    /// that pastes. On unless the user turned it off.
    public var pasteTargetFormats: Bool {
        get { defaults.object(forKey: Self.pasteTargetFormatsKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.pasteTargetFormatsKey) }
    }

    /// Settings > Apps: a rule per source app, as JSON. None unless the user added some, and
    /// none when the stored data cannot be read.
    public var appRules: [AppRule] {
        get {
            guard let data = defaults.data(forKey: Self.appRulesKey) else { return [] }
            return (try? JSONDecoder().decode([AppRule].self, from: data)) ?? []
        }
        nonmutating set { defaults.set(try? JSONEncoder().encode(newValue), forKey: Self.appRulesKey) }
    }

    /// Settings > General: show the result capsule after a run. On unless the user turned it off.
    public var showResultCapsule: Bool {
        get { defaults.object(forKey: Self.showResultCapsuleKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.showResultCapsuleKey) }
    }

    /// Settings > General: the Optimize Clipboard hotkey, as JSON. ⌃⇧C unless the user recorded
    /// another, and ⌃⇧C when the stored data cannot be read.
    public var hotkey: Shortcut {
        get {
            guard let data = defaults.data(forKey: Self.hotkeyKey) else { return .optimizeClipboard }
            return (try? JSONDecoder().decode(Shortcut.self, from: data)) ?? .optimizeClipboard
        }
        nonmutating set { defaults.set(try? JSONEncoder().encode(newValue), forKey: Self.hotkeyKey) }
    }
}
