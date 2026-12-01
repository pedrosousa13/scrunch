import Foundation
import ScrunchCore
import Testing

/// An updater that only records what it was told, for update check tests.
final class FakeUpdater: Updater {
    var automaticallyChecksForUpdates = false
    /// False as when Sparkle failed to start, or while a check is already running.
    var canCheckForUpdates = true {
        didSet { canCheckForUpdatesChanged?(canCheckForUpdates) }
    }
    var canCheckForUpdatesChanged: (@MainActor (Bool) -> Void)?
    private(set) var checks = 0

    func checkForUpdates() {
        checks += 1
    }
}

@MainActor @Suite struct UpdateCheckSettingTests {
    private let name = "scrunch-test-\(UUID().uuidString)"
    private let defaults: UserDefaults
    private let updater = FakeUpdater()

    init() {
        defaults = UserDefaults(suiteName: name)!
    }

    private func cleanUp() {
        defaults.removePersistentDomain(forName: name)
    }

    private func setting(_ updater: FakeUpdater? = nil) -> UpdateCheckSetting {
        UpdateCheckSetting(defaults: defaults, updater: updater ?? self.updater)
    }

    @Test func updateChecksAreOffUntilTheUserTurnsThemOn() {
        defer { cleanUp() }
        // Sparkle may remember an older choice of its own: Scrunch's wins.
        updater.automaticallyChecksForUpdates = true

        let setting = setting()

        #expect(!setting.isOn)
        #expect(!updater.automaticallyChecksForUpdates)
    }

    @Test func theUserIsAskedOnFirstLaunch() {
        defer { cleanUp() }

        #expect(setting().shouldAsk)
    }

    @Test func answeringYesTurnsAutomaticChecksOn() {
        defer { cleanUp() }
        let setting = setting()

        setting.set(true)

        #expect(setting.isOn)
        #expect(updater.automaticallyChecksForUpdates)
    }

    @Test func theUserIsAskedOnlyOnce() {
        defer { cleanUp() }

        setting().set(false)

        #expect(!setting().shouldAsk)
    }

    @Test func theChoiceStaysAcrossLaunches() {
        defer { cleanUp() }
        setting().set(true)

        let nextLaunch = FakeUpdater()
        let setting = setting(nextLaunch)

        #expect(setting.isOn)
        #expect(nextLaunch.automaticallyChecksForUpdates)
        #expect(!setting.shouldAsk)
    }

    @Test func turningItOffInSettingsStopsAutomaticChecks() {
        defer { cleanUp() }
        let setting = setting()
        setting.set(true)

        setting.set(false)

        #expect(!setting.isOn)
        #expect(!updater.automaticallyChecksForUpdates)
        #expect(!self.setting(FakeUpdater()).isOn)
    }

    @Test func checkForUpdatesChecksOnceEvenWhenAutomaticChecksAreOff() {
        // The menu's "Check for Updates…": the user asked, so it checks now.
        defer { cleanUp() }
        let setting = setting()

        setting.checkNow()

        #expect(updater.checks == 1)
        #expect(!updater.automaticallyChecksForUpdates)
        #expect(!setting.isOn)
    }

    @Test func checkForUpdatesIsUnavailableWhenTheUpdaterCannotCheck() {
        // Sparkle did not start: a build with no public key.
        defer { cleanUp() }
        updater.canCheckForUpdates = false
        let setting = setting()

        #expect(!setting.canCheckNow)
        setting.checkNow()
        #expect(updater.checks == 0)
    }

    @Test func checkForUpdatesFollowsTheUpdater() {
        // Unavailable while a check runs, available again after it.
        defer { cleanUp() }
        let setting = setting()
        #expect(setting.canCheckNow)

        updater.canCheckForUpdates = false
        #expect(!setting.canCheckNow)

        updater.canCheckForUpdates = true
        #expect(setting.canCheckNow)
    }
}
