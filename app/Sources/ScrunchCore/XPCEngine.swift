import Foundation
import ScrunchDecoderProtocol

/// `Engine` backed by the decoder helper, an XPC service with its own App Sandbox and no file
/// or network entitlements.
///
/// One connection is kept open between requests, so the helper stays warm. When the helper
/// crashes, or its connection is interrupted or invalidated, the request in flight fails and
/// the next request opens a new connection, which relaunches the helper.
///
/// macOS gives XPC services no reliable hard memory limit. Instead the engine rejects images
/// over `MAX_PIXELS` or `MAX_DIMENSION` before it allocates their pixels, every request here
/// fails after `timeout`, and the helper exits when a request runs past
/// `DecoderHelper.watchdogTimeout`. XPC runs one helper process per app, so after a timeout the
/// next request waits for that stuck helper to exit, then gets a fresh one. launchd relaunches
/// a service no sooner than 10 s after its previous launch, so that can add a few seconds when
/// the helper got stuck soon after it started.
public final class XPCEngine: Engine, @unchecked Sendable {
    public static let defaultTimeout = DecoderHelper.requestTimeout

    private let timeout: Duration
    private let helperWatchdog: Duration
    private let makeConnection: @Sendable () -> NSXPCConnection
    private let lock = NSLock()
    private var current: NSXPCConnection?
    /// The connection to a helper whose request timed out, until that helper exits.
    private var stuck: (connection: NSXPCConnection, exited: Signal, deadline: ContinuousClock.Instant)?

    /// Connects to the decoder helper embedded in the app.
    public convenience init(timeout: Duration = defaultTimeout) {
        self.init(timeout: timeout) { NSXPCConnection(serviceName: DecoderHelper.serviceName) }
    }

    /// - Parameters:
    ///   - helperWatchdog: how long a request may run before the helper exits.
    ///   - makeConnection: opens a new, not yet resumed, connection to a helper.
    public init(
        timeout: Duration = defaultTimeout,
        helperWatchdog: Duration = DecoderHelper.watchdogTimeout,
        makeConnection: @escaping @Sendable () -> NSXPCConnection
    ) {
        self.timeout = timeout
        self.helperWatchdog = helperWatchdog
        self.makeConnection = makeConnection
    }

    deinit {
        current?.invalidate()
        stuck?.connection.invalidate()
    }

    public func optimize(_ image: Data, quality: QualityPreset) async throws(EngineFailure) -> OptimizeOutcome {
        try await call { helper, finish in
            helper.optimize(image, quality: quality.rawValue) { data, reason, error in
                if let error {
                    finish(.failure(.rejected(error)))
                } else if let data {
                    finish(.success(.smaller(data)))
                } else if let reason = reason.flatMap(UnchangedReason.init(rawValue:)) {
                    finish(.success(.unchanged(reason)))
                } else {
                    finish(.failure(.rejected("the decoder sent no image and no reason")))
                }
            }
        }
    }

    public func convert(_ image: Data, to format: ImageType, quality: QualityPreset) async throws(EngineFailure) -> Data {
        try await call { helper, finish in
            helper.convert(image, format: format.rawValue, quality: quality.rawValue) { data, error in
                if let data, error == nil {
                    finish(.success(data))
                } else {
                    finish(.failure(.rejected(error ?? "the decoder sent no image")))
                }
            }
        }
    }

    public func isOpaque(_ image: Data) async throws(EngineFailure) -> Bool {
        try await call { helper, finish in
            helper.isOpaque(image) { opaque, error in
                finish(error.map { .failure(.rejected($0)) } ?? .success(opaque))
            }
        }
    }

    public func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage {
        try await call { helper, finish in
            helper.decode(image) { rgba, width, height, error in
                if let rgba, error == nil {
                    finish(.success(DecodedImage(width: width, height: height, rgba: rgba)))
                } else {
                    finish(.failure(.rejected(error ?? "no pixels")))
                }
            }
        }
    }

    #if DEBUG
    /// Makes the helper crash. Throws the `.helperFailed` that the crash causes.
    public func crashHelperForTesting() async throws(EngineFailure) {
        try await call { helper, finish in
            helper.crashForTesting { finish(.success(())) }
        }
    }

    /// Sends a request that blocks the helper for `seconds`.
    public func stallHelperForTesting(seconds: Double) async throws(EngineFailure) {
        try await call { helper, finish in
            helper.stallForTesting(seconds: seconds) { finish(.success(())) }
        }
    }

    /// The helper's process ID.
    public func helperProcessIDForTesting() async throws(EngineFailure) -> Int32 {
        try await call { helper, finish in
            helper.processIDForTesting { finish(.success($0)) }
        }
    }
    #endif

    private typealias Finish<T> = @Sendable (Result<T, EngineFailure>) -> Void

    /// Sends one request and waits for its reply, a connection error, the timeout or the
    /// cancellation of the calling task, whichever comes first.
    private func call<T: Sendable>(
        _ send: (DecoderXPC, @escaping Finish<T>) -> Void
    ) async throws(EngineFailure) -> T {
        let connection = await connection()
        let id = ObjectIdentifier(connection)
        let start = ContinuousClock.now
        let once = Once<Result<T, EngineFailure>>()
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                once.attach(continuation)
                let finish: Finish<T> = { once.resume($0) }
                let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                    finish(.failure(.helperFailed(error.localizedDescription)))
                }
                guard let helper = proxy as? DecoderXPC else {
                    finish(.failure(.helperFailed("the decoder interface is wrong")))
                    return
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout.timeInterval) { [weak self] in
                    if once.resume(.failure(.timedOut)) { self?.retire(id, requestStart: start) }
                }
                send(helper, finish)
            }
        } onCancel: {
            once.resume(.failure(.cancelled))
        }
        return try result.get()
    }

    /// After a timeout, waits until the stuck helper exits (or should have), so the next
    /// connection reaches a fresh helper process.
    private func waitForStuckHelper() async {
        if let stuck = lock.withLock({ stuck }) {
            await stuck.exited.wait(until: stuck.deadline)
            lock.withLock { if self.stuck?.exited === stuck.exited { self.stuck = nil } }
            stuck.connection.invalidate()
        }
    }

    private func connection() async -> NSXPCConnection {
        await waitForStuckHelper()
        return lock.withLock {
            if let current { return current }
            let connection = makeConnection()
            connection.remoteObjectInterface = NSXPCInterface(with: DecoderXPC.self)
            // A crashed helper interrupts the connection; open a new one for the next request.
            let id = ObjectIdentifier(connection)
            connection.interruptionHandler = { [weak self] in self?.drop(id) }
            connection.invalidationHandler = { [weak self] in self?.drop(id) }
            connection.resume()
            current = connection
            return connection
        }
    }

    /// The request on this connection timed out, so its helper may be stuck. The helper's
    /// watchdog makes it exit; until then the next request waits rather than reach it.
    private func retire(_ id: ObjectIdentifier, requestStart: ContinuousClock.Instant) {
        lock.withLock {
            guard let current, ObjectIdentifier(current) == id else { return }
            self.current = nil
            stuck = (current, Signal(), requestStart + helperWatchdog + .seconds(1))
        }
    }

    /// Stops using the connection with this identity: its helper exited or it failed.
    private func drop(_ id: ObjectIdentifier) {
        let dropped: NSXPCConnection? = lock.withLock {
            if let stuck, ObjectIdentifier(stuck.connection) == id {
                stuck.exited.fire()
                return nil
            }
            guard let current, ObjectIdentifier(current) == id else { return nil }
            self.current = nil
            return current
        }
        dropped?.invalidate()
    }
}

/// Resumes a continuation once with the first result it gets; later results are ignored.
/// A result that arrives before the continuation is attached is kept until then.
private final class Once<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    private var result: T?
    private var done = false

    func attach(_ continuation: CheckedContinuation<T, Never>) {
        let early: T? = lock.withLock {
            if let result { return result }
            self.continuation = continuation
            return nil
        }
        if let early { continuation.resume(returning: early) }
    }

    /// Returns false when a result was already delivered.
    @discardableResult
    func resume(_ value: T) -> Bool {
        let (accepted, continuation): (Bool, CheckedContinuation<T, Never>?) = lock.withLock {
            guard !done else { return (false, nil) }
            done = true
            defer { self.continuation = nil }
            if self.continuation == nil { result = value }
            return (true, self.continuation)
        }
        continuation?.resume(returning: value)
        return accepted
    }
}

/// Fires once; waiters wake when it fires or at their deadline.
private final class Signal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func fire() {
        let woken = lock.withLock {
            fired = true
            defer { waiters = [] }
            return waiters
        }
        woken.forEach { $0.resume() }
    }

    func wait(until deadline: ContinuousClock.Instant) async {
        let remaining = deadline - .now
        guard remaining > .zero else { return }
        await withCheckedContinuation { continuation in
            let waiting = lock.withLock {
                if fired { return false }
                waiters.append(continuation)
                return true
            }
            guard waiting else { return continuation.resume() }
            DispatchQueue.global().asyncAfter(deadline: .now() + remaining.timeInterval) { [weak self] in
                self?.fire()
            }
        }
    }
}

private extension Duration {
    var timeInterval: TimeInterval {
        let (seconds, attoseconds) = components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }
}
