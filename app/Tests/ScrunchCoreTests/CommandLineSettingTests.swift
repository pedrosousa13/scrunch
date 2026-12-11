import Foundation
import ScrunchCore
import Testing

/// The broker's launch agent as macOS would hold it, for command line setting tests: it only
/// records its status and how often it was registered.
final class FakeBrokerAgent: BrokerAgent {
    var status = BrokerAgentStatus.notRegistered
    /// What `register` leaves: `.enabled`, or `.requiresApproval` when the user turned Scrunch's
    /// background items off in Login Items.
    var statusAfterRegister = BrokerAgentStatus.enabled
    /// Thrown by `register`, as macOS does when it refuses the launch agent.
    var failure: (any Error)?
    private(set) var registrations = 0
    private(set) var unregistrations = 0

    func register() throws {
        registrations += 1
        if let failure { throw failure }
        status = statusAfterRegister
    }

    func unregister() throws {
        unregistrations += 1
        status = .notRegistered
    }
}

@MainActor @Suite struct CommandLineSettingTests {
    private let name = "scrunch-test-\(UUID().uuidString)"
    private let defaults: UserDefaults
    private let agent = FakeBrokerAgent()

    init() {
        defaults = UserDefaults(suiteName: name)!
    }

    private func cleanUp() {
        defaults.removePersistentDomain(forName: name)
    }

    /// The setting as Scrunch's launch starts it.
    private func launch() -> CommandLineSetting {
        let setting = CommandLineSetting(defaults: defaults, agent: agent)
        setting.start()
        return setting
    }

    @Test func theCommandLineIsOffUntilTheUserTurnsItOnAndNothingIsRegistered() {
        defer { cleanUp() }

        let setting = launch()

        #expect(!setting.isOn)
        #expect(agent.registrations == 0)
        #expect(agent.unregistrations == 0)
    }

    @Test func turningItOnRegistersTheBrokerAndIsKept() {
        defer { cleanUp() }

        launch().set(true)
        let relaunched = launch()

        #expect(relaunched.isOn)
        #expect(agent.status == .enabled)
    }

    @Test func turningItOffUnregistersTheBrokerAndIsKept() {
        defer { cleanUp() }
        launch().set(true)

        launch().set(false)

        #expect(!launch().isOn)
        #expect(agent.status == .notRegistered)
        #expect(agent.unregistrations == 1)
    }

    /// The user removed the launch agent, or a new copy of Scrunch replaced the old one: launch
    /// registers it again while the switch is on.
    @Test func aLaunchWithTheSwitchOnRegistersTheBrokerWhenItIsNotRegistered() {
        defer { cleanUp() }
        launch().set(true)
        agent.status = .notRegistered

        _ = launch()

        #expect(agent.status == .enabled)
        #expect(agent.registrations == 2)
    }

    @Test func aLaunchWithTheBrokerRegisteredLeavesItAlone() {
        defer { cleanUp() }
        launch().set(true)

        _ = launch()

        #expect(agent.registrations == 1)
    }

    @Test func aBrokerTheUserTurnedOffInLoginItemsAsksForApproval() {
        defer { cleanUp() }
        agent.statusAfterRegister = .requiresApproval

        let setting = launch()
        setting.set(true)

        #expect(setting.isOn)
        #expect(setting.needsApproval)
    }

    @Test func theUserAllowingItInLoginItemsShowsOnRefresh() {
        defer { cleanUp() }
        agent.statusAfterRegister = .requiresApproval
        let setting = launch()
        setting.set(true)

        agent.status = .enabled
        setting.refresh()

        #expect(!setting.needsApproval)
    }

    @Test func whenMacOSRefusesTheBrokerTheSwitchStaysOffAndSaysSo() {
        defer { cleanUp() }
        agent.failure = CocoaError(.featureUnsupported)

        let setting = launch()
        setting.set(true)

        #expect(!setting.isOn)
        #expect(setting.refused)
        #expect(!launch().isOn)
    }
}
