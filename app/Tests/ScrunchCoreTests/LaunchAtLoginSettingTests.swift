import ScrunchCore
import Testing

@MainActor @Suite struct LaunchAtLoginSettingTests {
    private struct Refused: Error {}
    private let loginItem = FakeLaunchAtLogin()

    @Test func turningItOnOpensScrunchAtLogin() {
        let setting = LaunchAtLoginSetting(launchAtLogin: loginItem)

        setting.set(true)

        #expect(loginItem.isEnabled)
        #expect(setting.isOn)
        #expect(!setting.refused)
    }

    @Test func turningItOffStopsOpeningScrunchAtLogin() {
        loginItem.isEnabled = true
        let setting = LaunchAtLoginSetting(launchAtLogin: loginItem)

        setting.set(false)

        #expect(!loginItem.isEnabled)
        #expect(!setting.isOn)
        #expect(!setting.refused)
    }

    @Test func whenMacOSRefusesToTurnItOnItStaysOffWithTheHint() {
        loginItem.failure = Refused()
        let setting = LaunchAtLoginSetting(launchAtLogin: loginItem)

        setting.set(true)

        #expect(!setting.isOn)
        #expect(setting.refused)
    }

    @Test func whenMacOSRefusesToTurnItOffItStaysOnWithTheHint() {
        loginItem.isEnabled = true
        loginItem.failure = Refused()
        let setting = LaunchAtLoginSetting(launchAtLogin: loginItem)

        setting.set(false)

        #expect(setting.isOn)
        #expect(setting.refused)
    }

    @Test func aChangeInSystemSettingsShowsWhenSettingsOpensAgain() {
        let setting = LaunchAtLoginSetting(launchAtLogin: loginItem)
        #expect(!setting.isOn)

        // Turned on in System Settings > General > Login Items.
        loginItem.isEnabled = true
        setting.refresh()
        #expect(setting.isOn)

        loginItem.isEnabled = false
        setting.refresh()
        #expect(!setting.isOn)
    }

    @Test func openingSettingsAgainClearsTheHint() {
        loginItem.failure = Refused()
        let setting = LaunchAtLoginSetting(launchAtLogin: loginItem)
        setting.set(true)

        setting.refresh()

        #expect(!setting.refused)
    }

    @Test func eachRefusalInARowPutsTheSwitchBack() {
        // The second refusal changes neither `isOn` nor `refused`; `refusals` still changes, so
        // the switch the user flipped goes back again.
        loginItem.failure = Refused()
        let setting = LaunchAtLoginSetting(launchAtLogin: loginItem)

        setting.set(true)
        #expect(!setting.isOn)
        #expect(setting.refusals == 1)

        setting.set(true)
        #expect(!setting.isOn)
        #expect(setting.refusals == 2)
    }
}
