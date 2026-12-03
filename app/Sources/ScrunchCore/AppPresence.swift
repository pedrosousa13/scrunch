import AppKit

/// Where Scrunch shows itself: the menu bar icon and the Dock icon, from Settings > General (#23).
/// Automatic mode and the hotkey work without either icon.
public struct AppPresence: Equatable, Sendable {
    public var showInMenuBar: Bool
    public var showInDock: Bool

    public init(showInMenuBar: Bool, showInDock: Bool) {
        self.showInMenuBar = showInMenuBar
        self.showInDock = showInDock
    }

    /// Regular (a Dock icon) with Show in Dock on; accessory (a menu bar app) otherwise. With it
    /// off, the Dock icon shows only while onboarding or Settings is open (docs/design/README.md),
    /// so their window can be found again.
    public func activationPolicy(settingsOpen: Bool, onboardingOpen: Bool = false) -> NSApplication.ActivationPolicy {
        showInDock || settingsOpen || onboardingOpen ? .regular : .accessory
    }

    /// What opening Scrunch again (Finder, Spotlight, Launchpad, `open -a`, a Dock click) shows:
    /// onboarding while it is open, Settings otherwise. Settings opens with any icons, so a user
    /// whose menu bar panel does not open can still get in (#77).
    public func reopenAction(onboardingOpen: Bool) -> ReopenAction {
        onboardingOpen ? .showOnboarding : .showSettings
    }

    /// Whether launching opens Settings: when the user launched Scrunch (Finder, Spotlight,
    /// `open -a`) with both icons hidden, since nothing else shows that it is running. A launch
    /// at login stays silent; automatic mode and the hotkey still run.
    public func launchOpensSettings(launchedAtLogin: Bool) -> Bool {
        !hasIcon && !launchedAtLogin
    }

    /// Whether `launchEvent`, the Apple Event that launched the app, came from a login item:
    /// macOS marks the open-application event with `keyAELaunchedAsLogInItem`.
    public static func launchedAtLogin(_ launchEvent: NSAppleEventDescriptor?) -> Bool {
        guard let launchEvent, launchEvent.eventClass == AEEventClass(kCoreEventClass),
              launchEvent.eventID == AEEventID(kAEOpenApplication) else { return false }
        return launchEvent.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
            == OSType(keyAELaunchedAsLogInItem)
    }

    /// Hiding the last icon is allowed, after a one-line confirmation that says how to get back.
    public func needsConfirmation(toChangeTo new: AppPresence) -> Bool {
        hasIcon && !new.hasIcon
    }

    private var hasIcon: Bool { showInMenuBar || showInDock }
}

/// The window that opening Scrunch again brings to the front: `AppPresence.reopenAction`.
public enum ReopenAction: Equatable, Sendable {
    case showOnboarding
    case showSettings
}
