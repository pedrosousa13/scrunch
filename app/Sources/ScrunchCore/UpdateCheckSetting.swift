import Foundation
import Observation

/// Check for updates (#4): the only network traffic Scrunch makes (ADR-0002, "Privacy"). Off
/// until the user turns it on. The user is asked once, at first launch; Settings > Advanced
/// changes the choice later. Scrunch's stored choice drives Sparkle's automatic checks, so an
/// older choice Sparkle remembers on its own never turns them on.
@MainActor
@Observable
public final class UpdateCheckSetting {
    private static let checkForUpdatesKey = "checkForUpdates"
    private static let askedKey = "checkForUpdatesAsked"

    /// Whether Scrunch checks for updates on its own, about once a day.
    public private(set) var isOn: Bool
    /// True until the user has answered once: at first launch only.
    public private(set) var shouldAsk: Bool
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let updater: any Updater

    public init(defaults: UserDefaults = .standard, updater: any Updater) {
        self.defaults = defaults
        self.updater = updater
        isOn = defaults.bool(forKey: Self.checkForUpdatesKey)
        shouldAsk = !defaults.bool(forKey: Self.askedKey)
        updater.automaticallyChecksForUpdates = isOn
    }

    /// The user's answer at first launch, or the switch in Settings. Either way, the user is not
    /// asked again.
    public func set(_ on: Bool) {
        defaults.set(on, forKey: Self.checkForUpdatesKey)
        defaults.set(true, forKey: Self.askedKey)
        isOn = on
        shouldAsk = false
        updater.automaticallyChecksForUpdates = on
    }

    /// The menu's "Check for Updates…": the user asked, so it checks now, also while automatic
    /// checks are off.
    public func checkNow() {
        updater.checkForUpdates()
    }
}

/// The in-app updater. The app's one wraps Sparkle's `SPUUpdater`.
@MainActor
public protocol Updater: AnyObject {
    /// Sparkle checks about once a day while this is on.
    var automaticallyChecksForUpdates: Bool { get set }
    /// Checks now and shows the result.
    func checkForUpdates()
}
