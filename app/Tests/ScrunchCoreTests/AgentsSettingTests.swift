import Foundation
import ScrunchCore
import Testing

/// Settings > Advanced > "Allow AI agents (MCP)" (#146): off until the user turns it on, and kept
/// on this Mac.
@Suite struct AgentsSettingTests {
    private func withPrivateDefaults(_ body: (UserDefaults) -> Void) {
        let name = "scrunch-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        body(defaults)
    }

    @Test func aiAgentsAreOffUntilTheUserTurnsThemOn() {
        withPrivateDefaults { defaults in
            #expect(!AgentsSetting(defaults: defaults).isOn)
        }
    }

    @Test func turningAIAgentsOnOrOffIsRemembered() {
        withPrivateDefaults { defaults in
            AgentsSetting(defaults: defaults).isOn = true
            #expect(AgentsSetting(defaults: defaults).isOn)

            AgentsSetting(defaults: defaults).isOn = false
            #expect(!AgentsSetting(defaults: defaults).isOn)
        }
    }
}
