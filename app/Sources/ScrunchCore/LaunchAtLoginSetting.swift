import Observation

/// Settings > General > "Launch at login" (#68). The switch always shows the real login item
/// status, never a remembered choice: the user can change it in System Settings > General >
/// Login Items too.
@MainActor
@Observable
public final class LaunchAtLoginSetting {
    /// Whether Scrunch opens at login, as macOS last said.
    public private(set) var isOn: Bool
    /// macOS refused the last change: the switch went back to the real status. Shows the hint
    /// that points to Login Items.
    public private(set) var refused = false
    /// How many changes macOS has refused. Each refusal changes it, also when `isOn` and
    /// `refused` stay the same, so the view can put the switch the user flipped back.
    public private(set) var refusals = 0
    @ObservationIgnored private let loginItem: any LaunchAtLogin

    public init(launchAtLogin loginItem: any LaunchAtLogin) {
        self.loginItem = loginItem
        isOn = loginItem.isEnabled
    }

    /// Reads the status again, when Settings > General appears or Scrunch comes back, and clears
    /// the hint.
    public func refresh() {
        isOn = loginItem.isEnabled
        refused = false
    }

    /// Turns the login item on or off. When macOS refuses, `isOn` stays the real status, `refused`
    /// is set and `refusals` goes up.
    public func set(_ on: Bool) {
        do {
            try on ? loginItem.enable() : loginItem.disable()
            refused = false
        } catch {
            refused = true
            refusals += 1
        }
        isOn = loginItem.isEnabled
    }
}
