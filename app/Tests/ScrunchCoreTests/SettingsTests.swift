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

    @Test func qualityIsBalancedByDefault() {
        withPrivateDefaults { defaults in
            #expect(Settings(defaults: defaults).quality == .balanced)
        }
    }

    @Test func theChosenQualityIsRemembered() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).quality = .smallest

            #expect(Settings(defaults: defaults).quality == .smallest)
        }
    }

    @Test func anUnknownStoredQualityFallsBackToBalanced() {
        withPrivateDefaults { defaults in
            defaults.set("extreme", forKey: "quality")

            #expect(Settings(defaults: defaults).quality == .balanced)
        }
    }

    @Test func pasteTargetFormatsAreOnByDefault() {
        withPrivateDefaults { defaults in
            #expect(Settings(defaults: defaults).pasteTargetFormats)
        }
    }

    @Test func turningPasteTargetFormatsOffIsRemembered() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).pasteTargetFormats = false

            #expect(!Settings(defaults: defaults).pasteTargetFormats)
        }
    }

    @Test func pausingAutomaticModeIsRemembered() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).automaticMode = false

            #expect(!Settings(defaults: defaults).automaticMode)
        }
    }
}
