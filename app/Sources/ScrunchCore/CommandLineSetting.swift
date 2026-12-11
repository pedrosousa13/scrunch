import Foundation
import Observation

/// Settings > Advanced > "Command line" (#141, ADR-0001 amendment 2026-12-11): the switch that
/// lets the scrunch command reach Scrunch. Off until the user turns it on. On registers the
/// broker's launch agent, which macOS lists in System Settings > General > Login Items; off
/// unregisters it. So a user who never turns it on gets no Login Items entry and no Background
/// Items notification. The choice stays on this Mac, as update checks do: it is not exported.
@MainActor
@Observable
public final class CommandLineSetting {
    private static let key = "commandLine"

    /// Whether the user turned the command line on.
    public private(set) var isOn: Bool
    /// On, but the user turned Scrunch off in System Settings > General > Login Items: the
    /// command cannot reach Scrunch until they allow it there.
    public private(set) var needsApproval = false
    /// macOS refused the last turn on: the switch stayed off. Shows a hint.
    public private(set) var refused = false
    /// How many turns on macOS has refused. Each refusal changes it, also when `isOn` and
    /// `refused` stay the same, so the view can put the switch the user flipped back.
    public private(set) var refusals = 0
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let agent: any BrokerAgent

    public init(defaults: UserDefaults = .standard, agent: any BrokerAgent) {
        self.defaults = defaults
        self.agent = agent
        isOn = defaults.bool(forKey: Self.key)
    }

    /// At launch: registers the launch agent again while the switch is on, when macOS does not
    /// have it. Not in a test host, which would register the agent of a build that is gone when
    /// the test ends.
    public func start() {
        if isOn { try? ensureRegistered() }
        refresh()
    }

    /// Reads the launch agent's status again, when Settings > Advanced appears or Scrunch comes
    /// back, and clears the hint.
    public func refresh() {
        needsApproval = isOn && agent.status == .requiresApproval
        refused = false
    }

    /// The switch in Settings. When macOS refuses the launch agent, the switch stays off,
    /// `refused` is set and `refusals` goes up.
    public func set(_ on: Bool) {
        do {
            if on {
                try ensureRegistered()
            } else {
                try? agent.unregister()
            }
            defaults.set(on, forKey: Self.key)
            isOn = on
            refresh()
        } catch {
            refused = true
            refusals += 1
        }
    }

    /// Registers the launch agent unless macOS already has it. The user may have removed it, or a
    /// new copy of Scrunch may have replaced the one that registered it.
    private func ensureRegistered() throws {
        guard agent.status == .notRegistered || agent.status == .notFound else { return }
        try agent.register()
    }
}

/// The broker's launch agent. The app's one wraps `SMAppService.agent`.
@MainActor
public protocol BrokerAgent: AnyObject {
    var status: BrokerAgentStatus { get }
    func register() throws
    func unregister() throws
}

/// The launch agent's status, as `SMAppService.Status` gives it.
public enum BrokerAgentStatus: Sendable {
    case notRegistered
    case enabled
    /// Registered, but the user turned Scrunch off in System Settings > General > Login Items.
    case requiresApproval
    case notFound
}
