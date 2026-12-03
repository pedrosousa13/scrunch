import AppKit
import ScrunchCore
import Testing

@Suite struct AppPresenceTests {
    @Test func showInDockMakesScrunchARegularApp() {
        let presence = AppPresence(showInMenuBar: true, showInDock: true)

        #expect(presence.activationPolicy(settingsOpen: false) == .regular)
    }

    @Test func withoutTheDockIconScrunchIsAnAccessoryApp() {
        let presence = AppPresence(showInMenuBar: true, showInDock: false)

        #expect(presence.activationPolicy(settingsOpen: false) == .accessory)
    }

    @Test func theDockIconShowsWhileSettingsIsOpen() {
        let presence = AppPresence(showInMenuBar: false, showInDock: false)

        #expect(presence.activationPolicy(settingsOpen: true) == .regular)
    }

    @Test func theDockIconShowsWhileOnboardingIsOpen() {
        let presence = AppPresence(showInMenuBar: true, showInDock: false)

        #expect(presence.activationPolicy(settingsOpen: false, onboardingOpen: true) == .regular)
        #expect(presence.activationPolicy(settingsOpen: false, onboardingOpen: false) == .accessory)
    }

    @Test func hidingTheLastIconNeedsConfirmation() {
        let menuBarOnly = AppPresence(showInMenuBar: true, showInDock: false)
        let dockOnly = AppPresence(showInMenuBar: false, showInDock: true)
        let none = AppPresence(showInMenuBar: false, showInDock: false)

        #expect(menuBarOnly.needsConfirmation(toChangeTo: none))
        #expect(dockOnly.needsConfirmation(toChangeTo: none))
    }

    @Test func openingScrunchAgainOpensSettingsWithAnyIcons() {
        // The way in when the menu bar panel does not open (#77).
        for showInMenuBar in [true, false] {
            for showInDock in [true, false] {
                let presence = AppPresence(showInMenuBar: showInMenuBar, showInDock: showInDock)

                #expect(presence.reopenAction(onboardingOpen: false) == .showSettings)
            }
        }
    }

    @Test func openingScrunchAgainWhileOnboardingIsOpenBringsOnboardingToTheFront() {
        for showInMenuBar in [true, false] {
            for showInDock in [true, false] {
                let presence = AppPresence(showInMenuBar: showInMenuBar, showInDock: showInDock)

                #expect(presence.reopenAction(onboardingOpen: true) == .showOnboarding)
            }
        }
    }

    @Test func hidingAnIconWhileTheOtherShowsNeedsNoConfirmation() {
        let both = AppPresence(showInMenuBar: true, showInDock: true)

        #expect(!both.needsConfirmation(toChangeTo: AppPresence(showInMenuBar: false, showInDock: true)))
        #expect(!both.needsConfirmation(toChangeTo: AppPresence(showInMenuBar: true, showInDock: false)))
    }

    @Test func showingAnIconNeedsNoConfirmation() {
        let none = AppPresence(showInMenuBar: false, showInDock: false)

        #expect(!none.needsConfirmation(toChangeTo: AppPresence(showInMenuBar: true, showInDock: false)))
        #expect(!none.needsConfirmation(toChangeTo: AppPresence(showInMenuBar: false, showInDock: true)))
    }

    @Test func theUserLaunchingScrunchWithBothIconsHiddenOpensSettings() {
        #expect(AppPresence(showInMenuBar: false, showInDock: false).launchOpensSettings(launchedAtLogin: false))
    }

    @Test func launchingAtLoginWithBothIconsHiddenStaysSilent() {
        // Automatic mode and the hotkey still run; nothing shows.
        #expect(!AppPresence(showInMenuBar: false, showInDock: false).launchOpensSettings(launchedAtLogin: true))
    }

    @Test func launchingWithAnIconOpensNothing() {
        #expect(!AppPresence(showInMenuBar: true, showInDock: false).launchOpensSettings(launchedAtLogin: false))
        #expect(!AppPresence(showInMenuBar: false, showInDock: true).launchOpensSettings(launchedAtLogin: false))
    }

    @Test func launchingWithTheDefaultIconsOpensNothing() {
        let defaults = AppPresence(showInMenuBar: true, showInDock: false)

        #expect(!defaults.launchOpensSettings(launchedAtLogin: false))
        #expect(!defaults.launchOpensSettings(launchedAtLogin: true))
    }

    @Test func theLaunchEventOfALoginItemSaysLaunchedAtLogin() {
        let event = Self.openApplicationEvent()
        event.setParam(NSAppleEventDescriptor(enumCode: OSType(keyAELaunchedAsLogInItem)), forKeyword: AEKeyword(keyAEPropData))

        #expect(AppPresence.launchedAtLogin(event))
    }

    @Test func aLaunchFromFinderSpotlightOrOpenIsNotAtLogin() {
        #expect(!AppPresence.launchedAtLogin(Self.openApplicationEvent()))
        #expect(!AppPresence.launchedAtLogin(nil))
    }

    @Test func anEventOtherThanTheLaunchIsNotAtLogin() {
        let reopen = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEReopenApplication),
            targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID)
        )
        reopen.setParam(NSAppleEventDescriptor(enumCode: OSType(keyAELaunchedAsLogInItem)), forKeyword: AEKeyword(keyAEPropData))

        #expect(!AppPresence.launchedAtLogin(reopen))
    }

    private static func openApplicationEvent() -> NSAppleEventDescriptor {
        NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenApplication),
            targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID)
        )
    }
}
