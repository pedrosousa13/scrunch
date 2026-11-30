import Foundation

/// The first-launch onboarding window (docs/design/README.md, "Onboarding"): shown once, until
/// it closes for the first time.
public struct Onboarding {
    private static let completedKey = "onboardingCompleted"
    /// "Open Scrunch at login" starts checked, so closing early opens Scrunch at login.
    public static let defaultOpenAtLogin = true
    private let defaults: UserDefaults
    private let launchAtLogin: any LaunchAtLogin

    public init(defaults: UserDefaults = .standard, launchAtLogin: any LaunchAtLogin) {
        self.defaults = defaults
        self.launchAtLogin = launchAtLogin
    }

    /// True until onboarding has closed once.
    public var shouldShow: Bool {
        !defaults.bool(forKey: Self.completedKey)
    }

    /// The window closed, by Done or its close button: onboarding is done. Only then, so a crash
    /// part way shows it again at the next launch. `openAtLogin` is the window's checkbox, which
    /// starts as `defaultOpenAtLogin`. Returns false when macOS refused the login item;
    /// onboarding is done anyway.
    @discardableResult
    public func finish(openAtLogin: Bool) -> Bool {
        defaults.set(true, forKey: Self.completedKey)
        do {
            if openAtLogin {
                try launchAtLogin.enable()
            } else if launchAtLogin.isEnabled {
                try launchAtLogin.disable()
            }
            return true
        } catch {
            return false
        }
    }
}

/// Open Scrunch at login: a login item for the app. The app's one wraps `SMAppService.mainApp`.
public protocol LaunchAtLogin: AnyObject {
    var isEnabled: Bool { get }
    /// Throws when macOS refuses the login item.
    func enable() throws
    func disable() throws
}
