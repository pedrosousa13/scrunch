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
    /// Thrown by `unregister`.
    var unregisterFailure: (any Error)?
    private(set) var registrations = 0
    private(set) var unregistrations = 0

    func register() throws {
        registrations += 1
        if let failure { throw failure }
        status = statusAfterRegister
    }

    func unregister() throws {
        unregistrations += 1
        if let unregisterFailure { throw unregisterFailure }
        status = .notRegistered
    }
}

/// The app's local interface, for command line setting tests: it only records what it was told.
final class FakeLocalInterface: LocalInterfaceServing, @unchecked Sendable {
    enum Call { case start, stop }
    private(set) var calls: [Call] = []

    func start() { calls.append(.start) }
    func stop() { calls.append(.stop) }
}

@MainActor @Suite struct CommandLineSettingTests {
    private let name = "scrunch-test-\(UUID().uuidString)"
    private let defaults: UserDefaults
    private let agent = FakeBrokerAgent()
    private let interface = FakeLocalInterface()

    init() {
        defaults = UserDefaults(suiteName: name)!
    }

    private func cleanUp() {
        defaults.removePersistentDomain(forName: name)
    }

    /// The setting as Scrunch's launch starts it.
    private func launch() -> CommandLineSetting {
        let setting = CommandLineSetting(defaults: defaults, agent: agent)
        setting.interface = interface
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

    @Test func whenMacOSRefusesToUnregisterTheBrokerTheSwitchStaysOnAndSaysSo() {
        defer { cleanUp() }
        let setting = launch()
        setting.set(true)
        agent.unregisterFailure = CocoaError(.featureUnsupported)

        setting.set(false)

        #expect(setting.isOn)
        #expect(setting.refused)
        #expect(setting.refusals == 1)
        #expect(interface.calls == [.start])
        #expect(launch().isOn)
    }

    @Test func aLaunchServesTheLocalInterfaceOnlyWhileTheSwitchIsOn() {
        defer { cleanUp() }
        _ = launch()
        #expect(interface.calls.isEmpty)

        launch().set(true)
        _ = launch()

        #expect(interface.calls == [.start, .start])
    }

    /// Off then on again: the app registers with the broker at once, not after the host's retry.
    @Test func turningItOffStopsTheLocalInterfaceAndOnAgainStartsItAfresh() {
        defer { cleanUp() }
        let setting = launch()

        setting.set(true)
        setting.set(false)
        setting.set(true)

        #expect(interface.calls == [.start, .stop, .start])
    }

    @Test func aRefusedTurnOnDoesNotServeTheLocalInterface() {
        defer { cleanUp() }
        agent.failure = CocoaError(.featureUnsupported)

        launch().set(true)

        #expect(interface.calls.isEmpty)
    }

    /// The broker could not run until the user allowed Scrunch in Login Items: once they did, the
    /// app registers at once, not after the host's retry.
    @Test func theUserAllowingItInLoginItemsStartsTheLocalInterfaceAgain() {
        defer { cleanUp() }
        agent.statusAfterRegister = .requiresApproval
        let setting = launch()
        setting.set(true)

        agent.status = .enabled
        setting.refresh()
        setting.refresh()

        #expect(interface.calls == [.start, .start])
    }
}
