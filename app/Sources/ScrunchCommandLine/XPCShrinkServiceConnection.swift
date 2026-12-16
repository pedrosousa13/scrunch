import Foundation
import ScrunchServiceProtocol

/// The scrunch command's way to the running app (#141): asks the broker for the app's endpoint,
/// then sends the request there. Any broken connection is a `ShrinkServiceFailure`.
public struct XPCShrinkServiceConnection: ShrinkServiceConnection {
    private let brokerRequirement: String
    private let appRequirement: String
    private let connectToBroker: @Sendable () -> NSXPCConnection

    /// - Parameters:
    ///   - brokerRequirement: the code signing requirement the broker must meet (#263); in the
    ///     command, its Info.plist's `LocalInterface.brokerRequirementKey`.
    ///   - appRequirement: the one the app must meet before it gets a file; in the command, its
    ///     Info.plist's `LocalInterface.appRequirementKey`.
    ///   - connectToBroker: a new connection to the broker's caller service; in the command,
    ///     `NSXPCConnection(machServiceName: LocalInterface.callerServiceName(...))`.
    public init(
        brokerRequirement: String, appRequirement: String, connectToBroker: @escaping @Sendable () -> NSXPCConnection
    ) {
        self.brokerRequirement = brokerRequirement
        self.appRequirement = appRequirement
        self.connectToBroker = connectToBroker
    }

    public static let notRunning = "Scrunch is not running; open it and try again"
    /// No broker: the command line is off in Settings, so its launch agent is not registered, or
    /// the user turned Scrunch off in Login Items.
    static let noBroker = "Scrunch cannot be reached; turn on \"Allow the scrunch command\" in Scrunch's Settings > Advanced, and allow Scrunch in System Settings > General > Login Items if it is off there"
    static let broke = "the connection to Scrunch broke before it answered"
    /// The app's endpoint answered without the app's code signature (#263).
    static let notScrunch = "Scrunch cannot be reached; the app that answered is not Scrunch"

    public func shrink(_ request: ShrinkRequest, handles: [FileHandle]) async throws -> ShrinkResponse {
        let wire = try request.wire()
        let answer = try await callApp(carryingFiles: true) { proxy, done in
            proxy.shrink(wire, handles: handles) { done(.success($0)) }
        }
        do {
            return try ShrinkResponse(wire: answer)
        } catch {
            throw ShrinkServiceFailure(message: "Scrunch's answer could not be read")
        }
    }

    public func settings() async throws -> SettingsResponse {
        let answer = try await callApp(carryingFiles: false) { proxy, done in
            proxy.settings { done(.success($0)) }
        }
        do {
            return try SettingsResponse(wire: answer)
        } catch {
            throw ShrinkServiceFailure(message: "Scrunch's answer could not be read")
        }
    }

    public func backupsInUse() async throws -> Set<UUID> {
        let answer = try await callApp(carryingFiles: false) { proxy, done in
            proxy.backupsInUse { done(.success($0)) }
        }
        guard let ids = LocalInterface.backupIDs(wire: answer) else {
            throw ShrinkServiceFailure(message: "Scrunch's answer could not be read")
        }
        return ids
    }

    /// Gets the running app's endpoint from the broker, then calls `body` on the app and waits
    /// for its one reply. When `body` carries files, a call that carries none comes back first.
    private func callApp(
        carryingFiles: Bool,
        _ body: (any ShrinkServiceXPC, @escaping @Sendable (Result<Data, ShrinkServiceFailure>) -> Void) -> Void
    ) async throws -> Data {
        let broker = connectToBroker()
        defer { broker.invalidate() }
        broker.remoteObjectInterface = LocalInterface.brokerInterface()
        // Another process of the user's could answer on the broker's Mach service and get the
        // files: a broker without Scrunch's code signature is no broker.
        broker.setCodeSigningRequirement(brokerRequirement)
        broker.resume()
        let endpoint = try await call(broker, failure: Self.noBroker, notMet: Self.noBroker) { (proxy: any ServiceBrokerXPC, done) in
            proxy.endpoint { done(.success($0)) }
        }
        guard let endpoint else { throw ShrinkServiceFailure(message: Self.notRunning) }
        let app = NSXPCConnection(listenerEndpoint: endpoint)
        defer { app.invalidate() }
        app.remoteObjectInterface = LocalInterface.shrinkServiceInterface()
        app.setCodeSigningRequirement(appRequirement)
        app.resume()
        // XPC checks the requirement on the app's replies, not before it sends: a first call that
        // carries no file must come back before one that does.
        if carryingFiles {
            _ = try await call(app, failure: Self.broke, notMet: Self.notScrunch) { (proxy: any ShrinkServiceXPC, done) in
                proxy.settings { done(.success($0)) }
            }
        }
        return try await call(app, failure: Self.broke, notMet: Self.notScrunch, body)
    }

    /// Calls `body` on `connection`'s proxy and waits for its one reply; a connection error ends
    /// the wait with `failure` instead, or with `notMet` when the peer does not meet the code
    /// signing requirement. Whichever comes first wins.
    private func call<Proxy, Value: Sendable>(
        _ connection: NSXPCConnection, failure: String, notMet: String,
        _ body: (Proxy, @escaping @Sendable (Result<Value, ShrinkServiceFailure>) -> Void) -> Void
    ) async throws -> Value {
        let once = Once<Value>()
        return try await withCheckedThrowingContinuation { continuation in
            once.set(continuation)
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                let code = (error as NSError).code
                let message = code == NSXPCConnectionCodeSigningRequirementFailure ? notMet : failure
                once.finish(.failure(ShrinkServiceFailure(message: message)))
            }
            guard let proxy = proxy as? Proxy else {
                once.finish(.failure(ShrinkServiceFailure(message: failure)))
                return
            }
            body(proxy) { once.finish($0) }
        }
    }

    /// Resumes a continuation once, from whichever reply or error handler comes first.
    private final class Once<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Value, any Error>?

        func set(_ continuation: CheckedContinuation<Value, any Error>) {
            lock.withLock { self.continuation = continuation }
        }

        func finish(_ result: Result<Value, ShrinkServiceFailure>) {
            let continuation = lock.withLock {
                defer { self.continuation = nil }
                return self.continuation
            }
            continuation?.resume(with: result.mapError { $0 as any Error })
        }
    }
}
