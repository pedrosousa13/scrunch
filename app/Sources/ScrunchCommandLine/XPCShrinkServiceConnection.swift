import Foundation
import ScrunchServiceProtocol

/// The scrunch command's way to the running app (#141): asks the broker for the app's endpoint,
/// then sends the request there. Any broken connection is a `ShrinkServiceFailure`.
public struct XPCShrinkServiceConnection: ShrinkServiceConnection {
    private let connectToBroker: @Sendable () -> NSXPCConnection

    /// - Parameter connectToBroker: a new connection to the broker's caller service; in the
    ///   command, `NSXPCConnection(machServiceName: LocalInterface.callerServiceName(...))`.
    public init(connectToBroker: @escaping @Sendable () -> NSXPCConnection) {
        self.connectToBroker = connectToBroker
    }

    public static let notRunning = "Scrunch is not running; open it and try again"
    /// No broker: the command line is off in Settings, so its launch agent is not registered, or
    /// the user turned Scrunch off in Login Items.
    public static let noBroker = "Scrunch cannot be reached; turn on \"Allow the scrunch command\" in Scrunch's Settings > Advanced, and allow Scrunch in System Settings > General > Login Items if it is off there"
    static let broke = "the connection to Scrunch broke before it answered"

    public func shrink(_ request: ShrinkRequest, handles: [FileHandle]) async throws -> ShrinkResponse {
        let wire = try request.wire()
        let answer = try await callApp { proxy, done in
            proxy.shrink(wire, handles: handles) { done(.success($0)) }
        }
        do {
            return try ShrinkResponse(wire: answer)
        } catch {
            throw ShrinkServiceFailure(message: "Scrunch's answer could not be read")
        }
    }

    public func settings() async throws -> SettingsResponse {
        let answer = try await callApp { proxy, done in
            proxy.settings { done(.success($0)) }
        }
        do {
            return try SettingsResponse(wire: answer)
        } catch {
            throw ShrinkServiceFailure(message: "Scrunch's answer could not be read")
        }
    }

    /// Gets the running app's endpoint from the broker, then calls `body` on the app and waits
    /// for its one reply.
    private func callApp(
        _ body: (any ShrinkServiceXPC, @escaping @Sendable (Result<Data, ShrinkServiceFailure>) -> Void) -> Void
    ) async throws -> Data {
        let broker = connectToBroker()
        defer { broker.invalidate() }
        broker.remoteObjectInterface = LocalInterface.brokerInterface()
        broker.resume()
        let endpoint = try await call(broker, failure: Self.noBroker) { (proxy: any ServiceBrokerXPC, done) in
            proxy.endpoint { done(.success($0)) }
        }
        guard let endpoint else { throw ShrinkServiceFailure(message: Self.notRunning) }
        let app = NSXPCConnection(listenerEndpoint: endpoint)
        defer { app.invalidate() }
        app.remoteObjectInterface = LocalInterface.shrinkServiceInterface()
        app.resume()
        return try await call(app, failure: Self.broke, body)
    }

    /// Calls `body` on `connection`'s proxy and waits for its one reply; a connection error ends
    /// the wait with `failure` instead. Whichever comes first wins.
    private func call<Proxy, Value: Sendable>(
        _ connection: NSXPCConnection, failure: String,
        _ body: (Proxy, @escaping @Sendable (Result<Value, ShrinkServiceFailure>) -> Void) -> Void
    ) async throws -> Value {
        let once = Once<Value>()
        return try await withCheckedThrowingContinuation { continuation in
            once.set(continuation)
            let proxy = connection.remoteObjectProxyWithErrorHandler { _ in
                once.finish(.failure(ShrinkServiceFailure(message: failure)))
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
