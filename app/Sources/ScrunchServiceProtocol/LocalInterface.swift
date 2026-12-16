import Foundation

/// The app's side of the local interface (#141): what a caller sends over XPC once it has the
/// app's endpoint from the broker (`ServiceBrokerXPC`).
@objc public protocol ShrinkServiceXPC {
    /// `request` is a `ShrinkRequest` in its wire form, and `handles` the files it names by index.
    /// Replies with a `ShrinkResponse` in its wire form once every file is done.
    func shrink(_ request: Data, handles: [FileHandle], reply: @escaping @Sendable (Data) -> Void)
    /// Replies with a `SettingsResponse` in its wire form: the app's settings, for the MCP server
    /// (#146), only while "Allow AI agents (MCP)" is on.
    func settings(reply: @escaping @Sendable (Data) -> Void)
    /// Replies with the ids of the scrunch command's backups that History still uses (#256), as
    /// `LocalInterface.backupIDs(wire:)` reads them, so the command can prune the others.
    func backupsInUse(reply: @escaping @Sendable (Data) -> Void)
}

/// The broker: a launch agent in the app's bundle that publishes the local interface's Mach
/// services (ADR-0001, amendment 2026-12-11). A sandboxed app cannot publish a Mach service
/// itself, so the running app hands the broker its anonymous endpoint, and a caller gets it there.
@objc public protocol ServiceBrokerXPC {
    /// From the app, on `LocalInterface.appServiceName`: the endpoint callers reach it at, until
    /// this connection ends.
    func register(_ endpoint: NSXPCListenerEndpoint)
    /// From a caller: the running app's endpoint, or nil when no app is running.
    func endpoint(reply: @escaping @Sendable (NSXPCListenerEndpoint?) -> Void)
}

/// The names and interfaces both sides of the local interface use.
public enum LocalInterface {
    /// The Info.plist key that holds the build's application group, `$(SCRUNCH_APP_GROUP)`: the
    /// app's, the broker's and the scrunch command's. Debug has its own, so the Debug app and
    /// its command never reach the Release app.
    public static let appGroupKey = "ScrunchAppGroup"
    /// The broker's Info.plist key for the code signing requirement the app must meet to register.
    /// The scrunch command's Info.plist has it too: the app must meet it to get a file (#263).
    public static let appRequirementKey = "ScrunchAppRequirement"
    /// The scrunch command's Info.plist key for the code signing requirement the broker must meet
    /// before the command asks it for the app (#263).
    public static let brokerRequirementKey = "ScrunchBrokerRequirement"
    /// The app's answer to a request from an AI agent (#146) while "Allow AI agents (MCP)" is off.
    public static let agentsOff = "AI agents are off in Scrunch; turn on \"Allow AI agents (MCP)\" in Scrunch's Settings > Advanced"
    /// The app's answer to a convert or resize (#146) that does not come from an AI agent: only
    /// the MCP server converts and resizes.
    public static let agentsOnly = "Scrunch converts and resizes files only for AI agents, through scrunch mcp"

    /// Backup ids (#256) as they travel over the local interface: a JSON array of UUID strings.
    public static func wire(backupIDs: Set<UUID>) -> Data {
        (try? JSONEncoder().encode(backupIDs.map(\.uuidString).sorted())) ?? Data("[]".utf8)
    }

    /// The backup ids in `wire`; nil when it cannot be read.
    public static func backupIDs(wire: Data) -> Set<UUID>? {
        guard let strings = try? JSONDecoder().decode([String].self, from: wire) else { return nil }
        let ids = strings.compactMap(UUID.init(uuidString:))
        return ids.count == strings.count ? Set(ids) : nil
    }

    /// The application group in `bundle`'s Info.plist.
    public static func appGroup(in bundle: Bundle = .main) -> String? {
        bundle.object(forInfoDictionaryKey: appGroupKey) as? String
    }

    /// The Mach service a caller looks the app up at. It starts with the application group, the
    /// only names the sandboxed broker may publish and the sandboxed app may look up.
    public static func callerServiceName(appGroup: String) -> String { "\(appGroup).shrink" }

    /// The Mach service the app registers at; only the app's own code signature is accepted there.
    public static func appServiceName(appGroup: String) -> String { "\(appGroup).app" }

    public static func shrinkServiceInterface() -> NSXPCInterface {
        let interface = NSXPCInterface(with: ShrinkServiceXPC.self)
        interface.setClasses(
            NSSet(array: [NSArray.self, FileHandle.self]) as! Set<AnyHashable>, for: #selector(ShrinkServiceXPC.shrink(_:handles:reply:)), argumentIndex: 1,
            ofReply: false
        )
        return interface
    }

    public static func brokerInterface() -> NSXPCInterface {
        NSXPCInterface(with: ServiceBrokerXPC.self)
    }
}

/// The broker's state: the endpoint of the running app, while its connection lasts. Thread safe:
/// each connection calls in on its own queue.
public final class ServiceBroker: NSObject, @unchecked Sendable {
    private let lock = NSLock()
    private var app: (endpoint: NSXPCListenerEndpoint, connection: ObjectIdentifier)?

    override public init() {}

    /// Serves `connection`, from the app when `fromApp`, or from a caller, and resumes it. Only
    /// the app may register.
    public func accept(_ connection: NSXPCConnection, fromApp: Bool) {
        let id = ObjectIdentifier(connection)
        connection.exportedInterface = LocalInterface.brokerInterface()
        connection.exportedObject = Session(broker: self, connection: fromApp ? id : nil)
        if fromApp {
            connection.invalidationHandler = { [weak self] in self?.forget(id) }
            connection.interruptionHandler = { [weak self] in self?.forget(id) }
        }
        connection.resume()
    }

    private func remember(_ endpoint: NSXPCListenerEndpoint, from connection: ObjectIdentifier) {
        lock.withLock { app = (endpoint, connection) }
    }

    private func forget(_ connection: ObjectIdentifier) {
        lock.withLock {
            if app?.connection == connection { app = nil }
        }
    }

    private var endpoint: NSXPCListenerEndpoint? {
        lock.withLock { app?.endpoint }
    }

    /// One connection's view of the broker.
    private final class Session: NSObject, ServiceBrokerXPC, @unchecked Sendable {
        let broker: ServiceBroker
        /// The connection, when it is the app's; nil for a caller, which may not register.
        let connection: ObjectIdentifier?

        init(broker: ServiceBroker, connection: ObjectIdentifier?) {
            self.broker = broker
            self.connection = connection
        }

        func register(_ endpoint: NSXPCListenerEndpoint) {
            guard let connection else { return }
            broker.remember(endpoint, from: connection)
        }

        func endpoint(reply: @escaping @Sendable (NSXPCListenerEndpoint?) -> Void) {
            reply(broker.endpoint)
        }
    }
}
