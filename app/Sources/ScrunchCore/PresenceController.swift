import AppKit
import Observation

/// The menu bar icon and the Dock icon as the user set them (#23). Every change goes through
/// `request`, from Settings or from ⌘-dragging the icon out of the menu bar.
@MainActor
@Observable
public final class PresenceController {
    public private(set) var presence: AppPresence
    /// Hiding the last icon, waiting for the user to confirm it. Nil when nothing waits.
    public var pendingConfirmation: AppPresence? { pending?.presence }
    /// The waiting hide, and whether it came from ⌘-dragging the menu bar icon out, so the icon
    /// is already gone.
    private var pending: (presence: AppPresence, draggedOut: Bool)?
    /// While Settings is open the Dock icon shows, even with Show in Dock off. From the window
    /// showing until it closes; minimized or app-hidden still counts as open.
    public private(set) var isSettingsOpen = false
    /// While the onboarding window is open the Dock icon shows too, as for Settings.
    public private(set) var isOnboardingOpen = false
    /// The activation policy for the current icons: regular gives a Dock icon.
    public var activationPolicy: NSApplication.ActivationPolicy {
        presence.activationPolicy(settingsOpen: isSettingsOpen, onboardingOpen: isOnboardingOpen)
    }
    @ObservationIgnored private let settings: Settings
    @ObservationIgnored private let applyPolicy: (NSApplication.ActivationPolicy) -> Void

    /// Whether the menu bar icon is in the menu bar. Out while hiding it after a ⌘-drag waits for
    /// confirmation: the drag has already taken it out, and cancelling puts it back. A switch in
    /// Settings keeps it until the user confirms.
    public var showsMenuBarIcon: Bool {
        presence.showInMenuBar && pending?.draggedOut != true
    }

    /// Whether opening Scrunch again opens Settings: as `AppPresence` says, and while hiding the
    /// last icon waits for confirmation, so the dialog stays reachable after a ⌘-drag.
    public var reopenOpensSettings: Bool {
        presence.reopenOpensSettings || pendingConfirmation != nil
    }

    /// `applyPolicy` sets the app's activation policy after each change, without a restart.
    public init(settings: Settings, applyPolicy: @escaping (NSApplication.ActivationPolicy) -> Void = { _ in }) {
        self.settings = settings
        self.applyPolicy = applyPolicy
        presence = AppPresence(showInMenuBar: settings.showInMenuBar, showInDock: settings.showInDock)
    }

    /// Sets the app's activation policy for the stored icons, at launch.
    public func applyActivationPolicy() {
        applyPolicy(activationPolicy)
    }

    /// The Settings window is on screen: the caller checks `isVisible`. Minimized or app-hidden
    /// is not reported; only `settingsWindowClosed` closes Settings.
    public func settingsWindowShown() {
        guard !isSettingsOpen else { return }
        isSettingsOpen = true
        applyPolicy(activationPolicy)
    }

    /// The Settings window closed. A waiting hide is cancelled: its dialog went with the window.
    public func settingsWindowClosed() {
        guard isSettingsOpen else { return }
        cancel()
        isSettingsOpen = false
        applyPolicy(activationPolicy)
    }

    /// The onboarding window is on screen.
    public func onboardingWindowShown() {
        guard !isOnboardingOpen else { return }
        isOnboardingOpen = true
        applyPolicy(activationPolicy)
    }

    /// The onboarding window closed.
    public func onboardingWindowClosed() {
        guard isOnboardingOpen else { return }
        isOnboardingOpen = false
        applyPolicy(activationPolicy)
    }

    /// Opening Settings found no way to open it. With no window to show the confirmation, a
    /// waiting hide is cancelled so the icon comes back; an open window keeps its dialog.
    public func settingsFailedToOpen() {
        guard !isSettingsOpen else { return }
        cancel()
    }

    /// Applies `new` at once, unless it hides the last icon: that waits in `pendingConfirmation`.
    /// `draggedOut`: the change came from ⌘-dragging the menu bar icon out.
    public func request(_ new: AppPresence, draggedOut: Bool = false) {
        if presence.needsConfirmation(toChangeTo: new) {
            pending = (new, draggedOut)
        } else {
            apply(new)
        }
    }

    /// The user confirmed hiding both icons: Hide Both Icons, with the confirmation it answers.
    /// Applies even when the dialog's dismissal already cancelled it; SwiftUI does not promise
    /// which comes first.
    public func confirm(_ new: AppPresence) {
        apply(new)
    }

    /// The user kept the icon: Cancel, or any other way the confirmation went away.
    public func cancel() {
        pending = nil
    }

    private func apply(_ new: AppPresence) {
        cancel()
        presence = new
        settings.showInMenuBar = new.showInMenuBar
        settings.showInDock = new.showInDock
        applyPolicy(activationPolicy)
    }
}
