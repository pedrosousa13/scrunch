import AppKit
import Foundation
import ScrunchCore
import Testing

@MainActor @Suite struct PresenceControllerTests {
    private let name = "scrunch-test-\(UUID().uuidString)"
    private let defaults: UserDefaults
    private var settings: Settings { Settings(defaults: defaults) }

    init() {
        defaults = UserDefaults(suiteName: name)!
    }

    private func cleanUp() {
        defaults.removePersistentDomain(forName: name)
    }

    @Test func hidingOneIconWhileTheOtherShowsAppliesAndIsRemembered() {
        defer { cleanUp() }
        settings.showInDock = true
        let controller = PresenceController(settings: settings)

        controller.request(AppPresence(showInMenuBar: false, showInDock: true))

        #expect(controller.presence == AppPresence(showInMenuBar: false, showInDock: true))
        #expect(!settings.showInMenuBar)
    }

    @Test func hidingTheLastIconWaitsForConfirmation() {
        defer { cleanUp() }
        let controller = PresenceController(settings: settings)
        let none = AppPresence(showInMenuBar: false, showInDock: false)

        controller.request(none)

        #expect(controller.pendingConfirmation == none)
        #expect(controller.presence == AppPresence(showInMenuBar: true, showInDock: false))
        #expect(settings.showInMenuBar)
    }

    @Test func confirmingHidesBothIconsAndIsRemembered() {
        defer { cleanUp() }
        let controller = PresenceController(settings: settings)
        let none = AppPresence(showInMenuBar: false, showInDock: false)
        controller.request(none)

        controller.confirm(none)

        #expect(controller.presence == none)
        #expect(controller.pendingConfirmation == nil)
        #expect(!settings.showInMenuBar)
    }

    @Test func cancellingKeepsTheIcon() {
        defer { cleanUp() }
        let controller = PresenceController(settings: settings)
        controller.request(AppPresence(showInMenuBar: false, showInDock: false))

        controller.cancel()

        #expect(controller.presence == AppPresence(showInMenuBar: true, showInDock: false))
        #expect(controller.pendingConfirmation == nil)
        #expect(settings.showInMenuBar)
    }

    @Test func dismissingTheConfirmationWithoutAButtonCancelsIt() {
        // Escape, or the dialog going away with its window: SwiftUI only sets isPresented to false.
        defer { cleanUp() }
        let controller = PresenceController(settings: settings)
        controller.request(AppPresence(showInMenuBar: false, showInDock: false))

        controller.cancel()

        #expect(controller.pendingConfirmation == nil)
        #expect(controller.showsMenuBarIcon)
        #expect(settings.showInMenuBar)
    }

    @Test func hideBothIconsAppliesWhetherTheDialogDismissesBeforeOrAfterTheButton() {
        defer { cleanUp() }
        let none = AppPresence(showInMenuBar: false, showInDock: false)
        let dismissedFirst = PresenceController(settings: settings)
        dismissedFirst.request(none)

        dismissedFirst.cancel()
        dismissedFirst.confirm(none)

        #expect(dismissedFirst.presence == none)
        #expect(!settings.showInMenuBar)

        settings.showInMenuBar = true
        let buttonFirst = PresenceController(settings: settings)
        buttonFirst.request(none, draggedOut: true)

        buttonFirst.confirm(none)
        buttonFirst.cancel()

        #expect(buttonFirst.presence == none)
        #expect(!buttonFirst.showsMenuBarIcon)
        #expect(!settings.showInMenuBar)
    }

    @Test func aDraggedOutMenuBarIconStaysOutWhileItsHidingWaitsAndComesBackOnCancel() {
        // ⌘-dragging the icon out removes it before the user can confirm.
        defer { cleanUp() }
        let controller = PresenceController(settings: settings)
        #expect(controller.showsMenuBarIcon)

        controller.request(AppPresence(showInMenuBar: false, showInDock: false), draggedOut: true)
        #expect(!controller.showsMenuBarIcon)

        controller.cancel()
        #expect(controller.showsMenuBarIcon)
    }

    @Test func openingScrunchAgainWhileHidingTheLastIconWaitsOpensSettings() {
        // The ⌘-drag took the menu bar icon out; the confirmation must stay reachable.
        defer { cleanUp() }
        let controller = PresenceController(settings: settings)
        #expect(!controller.reopenOpensSettings)

        controller.request(AppPresence(showInMenuBar: false, showInDock: false))

        #expect(controller.reopenOpensSettings)
    }

    @Test func theActivationPolicyFollowsShowInDockAndSettingsBeingOpen() {
        defer { cleanUp() }
        var policies: [NSApplication.ActivationPolicy] = []
        let controller = PresenceController(settings: settings) { policies.append($0) }

        controller.request(AppPresence(showInMenuBar: true, showInDock: true))
        controller.request(AppPresence(showInMenuBar: true, showInDock: false))
        controller.settingsWindowShown()
        controller.settingsWindowClosed()

        #expect(policies == [.regular, .accessory, .regular, .accessory])
    }

    @Test func theDockIconShowsFromOnboardingShownUntilClosed() {
        defer { cleanUp() }
        var policies: [NSApplication.ActivationPolicy] = []
        let controller = PresenceController(settings: settings) { policies.append($0) }

        controller.onboardingWindowShown()
        #expect(controller.activationPolicy == .regular)

        controller.onboardingWindowClosed()
        #expect(controller.activationPolicy == .accessory)
        #expect(policies == [.regular, .accessory])
    }

    @Test func closingOnboardingKeepsTheDockIconWhileSettingsIsOpen() {
        defer { cleanUp() }
        let controller = PresenceController(settings: settings)
        controller.onboardingWindowShown()
        controller.settingsWindowShown()

        controller.onboardingWindowClosed()

        #expect(controller.activationPolicy == .regular)
    }

    @Test func applyingThePolicyAtLaunchAppliesTheStoredOne() {
        defer { cleanUp() }
        settings.showInDock = true
        var policies: [NSApplication.ActivationPolicy] = []
        let controller = PresenceController(settings: settings) { policies.append($0) }

        controller.applyActivationPolicy()

        #expect(policies == [.regular])
    }

    @Test func turningTheMenuBarIconOffInSettingsKeepsItUntilConfirmed() {
        defer { cleanUp() }
        let controller = PresenceController(settings: settings)
        let none = AppPresence(showInMenuBar: false, showInDock: false)

        controller.request(none)
        #expect(controller.showsMenuBarIcon)

        controller.confirm(none)
        #expect(!controller.showsMenuBarIcon)
    }

    @Test func minimizingOrHidingSettingsKeepsItOpenAndAWaitingHide() {
        // A minimized or app-hidden window is not visible, but it has not closed.
        defer { cleanUp() }
        let controller = PresenceController(settings: settings)
        let none = AppPresence(showInMenuBar: false, showInDock: false)
        controller.settingsWindowShown()
        controller.request(none)

        // Not visible is not reported; only closing closes Settings.

        #expect(controller.isSettingsOpen)
        #expect(controller.activationPolicy == .regular)
        #expect(controller.pendingConfirmation == none)
    }

    @Test func settingsIsOpenFromShownUntilClosed() {
        defer { cleanUp() }
        let controller = PresenceController(settings: settings)
        #expect(!controller.isSettingsOpen)

        controller.settingsWindowShown()
        controller.settingsWindowShown()
        #expect(controller.isSettingsOpen)
        #expect(controller.activationPolicy == .regular)

        controller.settingsWindowClosed()
        controller.settingsWindowClosed()
        #expect(!controller.isSettingsOpen)
        #expect(controller.activationPolicy == .accessory)

        controller.settingsWindowShown()
        #expect(controller.isSettingsOpen)
    }

    @Test func closingSettingsCancelsAWaitingHide() {
        // Never both icons gone with no dialog to confirm it.
        defer { cleanUp() }
        let controller = PresenceController(settings: settings)
        controller.settingsWindowShown()
        controller.request(AppPresence(showInMenuBar: false, showInDock: false), draggedOut: true)

        controller.settingsWindowClosed()

        #expect(controller.pendingConfirmation == nil)
        #expect(controller.showsMenuBarIcon)
    }

    @Test func settingsFailingToOpenCancelsAWaitingHide() {
        // After a ⌘-drag the icon is already out; with no Settings window there is no way back.
        defer { cleanUp() }
        let controller = PresenceController(settings: settings)
        controller.request(AppPresence(showInMenuBar: false, showInDock: false), draggedOut: true)

        controller.settingsFailedToOpen()

        #expect(controller.pendingConfirmation == nil)
        #expect(controller.showsMenuBarIcon)
    }

    @Test func settingsFailingToOpenAgainKeepsTheDialogInTheOpenWindow() {
        defer { cleanUp() }
        let controller = PresenceController(settings: settings)
        let none = AppPresence(showInMenuBar: false, showInDock: false)
        controller.settingsWindowShown()
        controller.request(none)

        controller.settingsFailedToOpen()

        #expect(controller.pendingConfirmation == none)
    }
}
