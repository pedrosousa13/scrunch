import Foundation
import ScrunchCore
import Testing

@Suite struct OnboardingTests {
    private let name = "scrunch-test-\(UUID().uuidString)"
    private let defaults: UserDefaults
    private let loginItem = FakeLaunchAtLogin()

    init() {
        defaults = UserDefaults(suiteName: name)!
    }

    private func cleanUp() {
        defaults.removePersistentDomain(forName: name)
    }

    private func onboarding() -> Onboarding {
        Onboarding(defaults: defaults, launchAtLogin: loginItem)
    }

    @Test func onboardingShowsOnFirstLaunch() {
        defer { cleanUp() }

        #expect(onboarding().shouldShow)
    }

    @Test func onboardingDoesNotShowAgainOnceItClosed() {
        defer { cleanUp() }

        onboarding().finish(openAtLogin: true)

        #expect(!onboarding().shouldShow)
    }

    @Test func closingEarlyLeavesBalancedTheDefaultHotkeyAndOpenAtLogin() {
        // Closed before step 3: "Open Scrunch at login" still has its default.
        defer { cleanUp() }

        onboarding().finish(openAtLogin: Onboarding.defaultOpenAtLogin)

        let settings = Settings(defaults: defaults)
        #expect(settings.quality == .balanced)
        #expect(settings.hotkey == .optimizeClipboard)
        #expect(loginItem.isEnabled)
    }

    @Test func uncheckingOpenAtLoginTurnsItOff() {
        // A login item left from an earlier install goes too.
        defer { cleanUp() }
        loginItem.isEnabled = true

        onboarding().finish(openAtLogin: false)

        #expect(!loginItem.isEnabled)
    }

    @Test func macOSRefusingTheLoginItemStillFinishesOnboarding() {
        defer { cleanUp() }
        loginItem.failure = CocoaError(.featureUnsupported)

        let applied = onboarding().finish(openAtLogin: true)

        #expect(!applied)
        #expect(!loginItem.isEnabled)
        #expect(!onboarding().shouldShow)
    }

    @Test func applyingOpenAtLoginReportsSuccess() {
        defer { cleanUp() }

        #expect(onboarding().finish(openAtLogin: true))
        #expect(onboarding().finish(openAtLogin: false))
    }

    @Test func thePresetAndHotkeyChosenInOnboardingStay() {
        // The window saves them through Settings as the user picks them.
        defer { cleanUp() }
        let other = Shortcut(keyCode: 40, modifiers: 4352)
        Settings(defaults: defaults).quality = .smallest
        Settings(defaults: defaults).hotkey = other

        onboarding().finish(openAtLogin: true)

        #expect(Settings(defaults: defaults).quality == .smallest)
        #expect(Settings(defaults: defaults).hotkey == other)
    }
}

final class FakeLaunchAtLogin: LaunchAtLogin {
    var isEnabled = false
    /// Thrown by `enable` and `disable`, as macOS does when it refuses the login item.
    var failure: (any Error)?

    func enable() throws {
        if let failure { throw failure }
        isEnabled = true
    }

    func disable() throws {
        if let failure { throw failure }
        isEnabled = false
    }
}
