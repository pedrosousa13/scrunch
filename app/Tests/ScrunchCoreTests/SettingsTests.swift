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

    @Test func thereAreNoAppRulesByDefault() {
        withPrivateDefaults { defaults in
            #expect(Settings(defaults: defaults).appRules == [])
        }
    }

    @Test func appRulesAreRemembered() {
        withPrivateDefaults { defaults in
            let rules = [
                AppRule(bundleID: "com.example.Design", name: "Design", action: .preset(.lossless)),
                AppRule(bundleID: "com.example.Passwords", name: "Passwords", action: .skip),
                AppRule(bundleID: "com.example.Chat", name: "Chat", action: .optimize),
            ]
            Settings(defaults: defaults).appRules = rules

            #expect(Settings(defaults: defaults).appRules == rules)
        }
    }

    @Test func unreadableAppRulesFallBackToNone() {
        withPrivateDefaults { defaults in
            defaults.set(Data("not json".utf8), forKey: "appRules")

            #expect(Settings(defaults: defaults).appRules == [])
        }
    }

    @Test func theResultCapsuleIsOnByDefault() {
        withPrivateDefaults { defaults in
            #expect(Settings(defaults: defaults).showResultCapsule)
        }
    }

    @Test func turningTheResultCapsuleOffIsRemembered() {
        withPrivateDefaults { defaults in
            Settings(defaults: defaults).showResultCapsule = false

            #expect(!Settings(defaults: defaults).showResultCapsule)
        }
    }
}
