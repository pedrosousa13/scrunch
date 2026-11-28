import Foundation
import ScrunchCore
import Testing

@Suite struct SettingsTests {
    private func withPrivateDefaults(_ body: (UserDefaults) -> Void) {
        let name = "scrunch-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        body(defaults)
    }

    @Test func automaticModeIsOnByDefault() {
        withPrivateDefaults { defaults in
            #expect(Settings(defaults: defaults).automaticMode)
        }
    }

    @Test func pausingAutomaticModeIsRemembered() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).automaticMode = false

            #expect(!Settings(defaults: defaults).automaticMode)
        }
    }
}
