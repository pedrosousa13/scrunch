import Foundation
import ScrunchServiceProtocol

/// The running app's end of the local interface (#141): serves `ShrinkServiceXPC` on an anonymous
/// listener, and keeps its endpoint registered with the broker, which callers ask for it. When
/// the broker restarts, the endpoint is registered again; when it cannot be reached, it is tried
/// again after `retryDelay`, until `stop()`. While stopped, it refuses new connections and has
/// closed the ones it had (#264).
public final class LocalInterfaceHost: NSObject, NSXPCListenerDelegate, LocalInterfaceServing, @unchecked Sendable {
    private let listener = NSXPCListener.anonymous()
    private let handler: any ShrinkRequestHandling
    private let connectToBroker: @Sendable () -> NSXPCConnection
    private let retryDelay: Duration
    private let lock = NSLock()
    /// Whether the listener was resumed: it stays so after `stop()`, which only ends `serving`.
    private var listening = false
    /// Whether new connections are accepted: from `start()` until `stop()`.
    private var serving = false
    /// The callers' connections, until they invalidate.
    private var connections: Set<NSXPCConnection> = []
    private var broker: NSXPCConnection?
    /// Goes up at each `start()` and `stop()`: a connection or retry of an older one gives up.
    private var generation = 0

    /// - Parameters:
    ///   - connectToBroker: a new connection to the broker's app service; in the app,
    ///     `NSXPCConnection(machServiceName: LocalInterface.appServiceName(...))`.
    public init(
        handler: any ShrinkRequestHandling, retryDelay: Duration = .seconds(60),
        connectToBroker: @escaping @Sendable () -> NSXPCConnection
    ) {
        self.handler = handler
        self.connectToBroker = connectToBroker
        self.retryDelay = retryDelay
        super.init()
    }

    /// Starts serving, and registers with the broker at once. Called again, it drops the broker
    /// connection it has, and any retry, and connects afresh.
    public func start() {
        let (resume, current, old) = lock.withLock {
            defer { listening = true }
            serving = true
            generation += 1
            return (!listening, generation, broker.take())
        }
        old?.invalidate()
        if resume {
            listener.delegate = self
            listener.resume()
        }
        connect(current)
    }

    /// Leaves the broker, which forgets the app, and stops trying to reach it. Closes every
    /// caller's connection, and refuses new ones until `start()`.
    public func stop() {
        let (old, callers) = lock.withLock {
            serving = false
            generation += 1
            defer { connections.removeAll() }
            return (broker.take(), connections)
        }
        old?.invalidate()
        callers.forEach { $0.invalidate() }
    }

    private func connect(_ current: Int) {
        let connection = connectToBroker()
        connection.remoteObjectInterface = LocalInterface.brokerInterface()
        // The broker exited and launchd starts it again on the next message: register again.
        connection.interruptionHandler = { [weak self, weak connection] in
            guard let self, let connection else { return }
            register(on: connection)
        }
        // No broker: its launch agent is not registered, or the user turned it off in Login Items.
        connection.invalidationHandler = { [weak self, retryDelay] in
            Task { [weak self] in
                try? await Task.sleep(for: retryDelay)
                guard let self, isCurrent(current) else { return }
                connect(current)
            }
        }
        let stale = lock.withLock {
            guard generation == current else { return true }
            broker = connection
            return false
        }
        guard !stale else { return }
        connection.resume()
        register(on: connection)
    }

    private func isCurrent(_ current: Int) -> Bool {
        lock.withLock { generation == current }
    }

    private func register(on connection: NSXPCConnection) {
        let proxy = connection.remoteObjectProxyWithErrorHandler { _ in } as? any ServiceBrokerXPC
        proxy?.register(listener.endpoint)
    }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = LocalInterface.shrinkServiceInterface()
        connection.exportedObject = Service(handler: handler)
        connection.invalidationHandler = { [weak self, weak connection] in
            guard let self, let connection else { return }
            _ = lock.withLock { connections.remove(connection) }
        }
        let accepted = lock.withLock {
            guard serving else { return false }
            connections.insert(connection)
            return true
        }
        guard accepted else { return false }
        connection.resume()
        return true
    }

    /// One caller's view of the app.
    private final class Service: NSObject, ShrinkServiceXPC, @unchecked Sendable {
        let handler: any ShrinkRequestHandling

        init(handler: any ShrinkRequestHandling) {
            self.handler = handler
        }

        func shrink(_ request: Data, handles: [FileHandle], reply: @escaping @Sendable (Data) -> Void) {
            let handler = handler
            Task {
                let response = if let request = try? ShrinkRequest(wire: request) {
                    await handler.handle(request, handles: handles)
                } else {
                    ShrinkResponse(error: "Scrunch could not read the request")
                }
                reply((try? response.wire()) ?? Data())
            }
        }

        func settings(reply: @escaping @Sendable (Data) -> Void) {
            let handler = handler
            Task { reply((try? await handler.settings().wire()) ?? Data()) }
        }

        func backupsInUse(reply: @escaping @Sendable (Data) -> Void) {
            let handler = handler
            Task { reply(LocalInterface.wire(backupIDs: await handler.backupsInUse())) }
        }
    }
}
