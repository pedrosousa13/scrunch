import Foundation

/// Settings > Advanced > "Allow AI agents (MCP)" (#146): the switch that lets the MCP server,
/// `scrunch mcp`, shrink, convert and resize files and read the settings. Off until the user turns
/// it on. The app checks it (`ShrinkRequestHandler`) for a request that says `client: agent`, for
/// every convert or resize request (one without `client: agent` is refused), and for every settings
/// request. A plain shrink that does not say `client: agent` is not checked. So the switch keeps
/// `scrunch mcp` out, not code that runs as the user: it is not access control (ADR-0001, "Allow
/// AI agents (#146)" and "Who may call (#141)"). The choice stays on this Mac, as the command
/// line's does: it is not exported. Sendable because `UserDefaults` is thread-safe, so the local
/// interface reads it off the main actor.
public struct AgentsSetting: @unchecked Sendable {
    private static let key = "allowAgents"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Whether the user turned AI agents on.
    public var isOn: Bool {
        get { defaults.bool(forKey: Self.key) }
        nonmutating set { defaults.set(newValue, forKey: Self.key) }
    }
}
