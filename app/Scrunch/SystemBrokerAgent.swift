import ScrunchCore
import ServiceManagement

/// The broker's launch agent (#141), `Contents/Library/LaunchAgents/ScrunchBroker.plist` in the
/// app's bundle, through `SMAppService.agent`. macOS lists it in System Settings > General >
/// Login Items while it is registered.
final class SystemBrokerAgent: BrokerAgent {
    private let service = SMAppService.agent(plistName: "ScrunchBroker.plist")

    var status: BrokerAgentStatus {
        switch service.status {
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notFound: .notFound
        default: .notRegistered
        }
    }

    func register() throws {
        try service.register()
    }

    func unregister() throws {
        try service.unregister()
    }
}
