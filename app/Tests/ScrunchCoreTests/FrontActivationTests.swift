import AppKit
import Foundation
import ScrunchCore
import Testing

/// Opening onboarding at first launch (#210): the app turns regular, then activates, and asks
/// again once if macOS left it inactive.
@MainActor @Suite struct FrontActivationTests {
    private let name = "scrunch-test-\(UUID().uuidString)"
    private let defaults: UserDefaults
    private let app = FakeApplication()
    private let icons: PresenceController
    private let window = FakeApplication.Window()

    init() {
        defaults = UserDefaults(suiteName: name)!
        icons = PresenceController(settings: Settings(defaults: defaults)) { [app] in
            app.setActivationPolicy($0)
        }
    }

    private func cleanUp() {
        defaults.removePersistentDomain(forName: name)
    }

    private func showOnboarding(_ activation: FrontActivation<FakeApplication>) {
        activation.bringToFront(window) { icons.onboardingWindowShown() }
    }

    @Test func thePolicyIsRegularBeforeActivationIsRequested() {
        defer { cleanUp() }
        let activation = FrontActivation(app: app)

        showOnboarding(activation)

        #expect(app.calls == [.policy(.regular), .activate, .orderFront])
    }

    @Test func anAppLeftInactiveActivatesAndOrdersFrontOnceMoreOnTheNextPass() {
        defer { cleanUp() }
        app.refusesActivation = true
        let activation = FrontActivation(app: app)
        showOnboarding(activation)

        app.runNextPasses()
        app.runNextPasses()

        #expect(app.calls == [.policy(.regular), .activate, .orderFront, .activate, .orderFront])
    }

    @Test func anActiveAppWhoseWindowIsNotKeyActivatesAndOrdersFrontOnceMoreOnTheNextPass() {
        defer { cleanUp() }
        app.refusesKeyWindow = true
        let activation = FrontActivation(app: app)
        showOnboarding(activation)

        app.runNextPasses()
        app.runNextPasses()

        #expect(app.calls == [.policy(.regular), .activate, .orderFront, .activate, .orderFront])
    }

    @Test func anAppThatBecameActiveIsNotActivatedAgain() {
        defer { cleanUp() }
        let activation = FrontActivation(app: app)
        showOnboarding(activation)

        app.runNextPasses()

        #expect(app.calls == [.policy(.regular), .activate, .orderFront])
    }

    @Test func anAppAlreadyActiveOnlyOrdersTheWindowFront() {
        defer { cleanUp() }
        app.isActive = true
        let activation = FrontActivation(app: app)
        showOnboarding(activation)

        app.runNextPasses()

        #expect(app.calls == [.policy(.regular), .orderFront])
    }
}

@MainActor final class FakeApplication: ActivatingApplication {
    final class Window {
        var isKey = false
    }
    enum Call: Equatable {
        case policy(NSApplication.ActivationPolicy)
        case activate
        case orderFront
    }

    private(set) var calls: [Call] = []
    var isActive = false
    /// macOS refuses the activation, as while the Gatekeeper prompt is active.
    var refusesActivation = false
    /// The window does not become key, as when another window takes focus.
    var refusesKeyWindow = false
    private var passes: [@MainActor () -> Void] = []

    func setActivationPolicy(_ policy: NSApplication.ActivationPolicy) { calls.append(.policy(policy)) }

    func activate() {
        calls.append(.activate)
        if !refusesActivation { isActive = true }
    }

    func orderFront(_ window: Window) {
        calls.append(.orderFront)
        if isActive && !refusesKeyWindow { window.isKey = true }
    }

    func isKey(_ window: Window) -> Bool { window.isKey }

    func onNextPass(_ body: @escaping @MainActor () -> Void) { passes.append(body) }

    /// Runs the work waiting for the next pass, as the run loop would.
    func runNextPasses() {
        let waiting = passes
        passes = []
        waiting.forEach { $0() }
    }
}
