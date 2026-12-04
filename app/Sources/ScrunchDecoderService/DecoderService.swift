import Foundation
import ScrunchDecoderProtocol
import ScrunchEngine
import Synchronization

/// Runs in the decoder helper: the only place the engine parses untrusted image bytes.
/// The helper has the App Sandbox and no file or network entitlements.
///
/// Every request runs under a watchdog. A request still running after `watchdog` makes the
/// helper exit: XPC runs one helper process per app, so stuck work would otherwise keep running
/// and slow every later request. The app's next request relaunches the helper.
///
/// When the last request in flight ends, the helper asks malloc to return its freed memory to
/// the OS, so it does not hold hundreds of MB while Scrunch sits idle in the menu bar (#75).
public final class DecoderService: NSObject, DecoderXPC, Sendable {
    private let watchdog: Duration
    private let budgetLimit: Duration
    private let onOverrun: @Sendable () -> Void
    private let search: Search
    /// The `optimize` searches running now, and the cancels that came first, for
    /// `cancelOptimize` (#28, #42).
    private let searches = Searches()
    private let idle: IdleTracker

    /// The engine call an `optimize` request makes.
    public typealias Search = @Sendable (Data, OptimizeOptions, Cancellation) throws -> OptimizeResult

    /// - Parameters:
    ///   - watchdog: how long a request may run before the helper exits.
    ///   - budgetLimit: the most budget an `optimize` request gets, whatever it asks for; the
    ///     watchdog allows for no more. Tests raise both so a search outlasts any delay.
    ///   - onOverrun: called when a request runs past `watchdog`; exits the helper.
    ///   - search: the engine's search. Tests replace it to hold a search in the engine.
    ///   - relieveMemory: called each time the last request in flight ends; returns freed
    ///     memory to the OS. Tests replace it to count the calls.
    public init(
        watchdog: Duration = DecoderHelper.watchdogTimeout,
        budgetLimit: Duration = DecoderHelper.optimizerBudget,
        onOverrun: @escaping @Sendable () -> Void = { _exit(EXIT_FAILURE) },
        search: @escaping Search = { try optimizeCancellable(input: $0, options: $1, cancellation: $2) },
        relieveMemory: @escaping @Sendable () -> Void = DecoderService.returnFreedMemory
    ) {
        self.watchdog = watchdog
        self.budgetLimit = budgetLimit
        self.onOverrun = onOverrun
        self.search = search
        self.idle = IdleTracker(onIdle: relieveMemory)
    }

    /// Asks every malloc zone to return the pages it holds free to the OS. The engine allocates
    /// through the system malloc, which keeps freed pages for reuse; after a run they are most
    /// of the helper's footprint. On macOS 27.2.1 the call returned no pages (#75).
    public static func returnFreedMemory() {
        malloc_zone_pressure_relief(nil, 0)
    }

    /// Sets up a connection accepted by the helper's listener to serve `exported`.
    public static func configure(_ connection: NSXPCConnection, exporting exported: NSObject = DecoderService()) {
        connection.exportedInterface = NSXPCInterface(with: DecoderXPC.self)
        connection.exportedObject = exported
        connection.resume()
    }

    public func optimize(
        _ image: Data, id: UUID, quality: String, budgetMilliseconds: Int, removeLocation: Bool, keepOtherMetadata: Bool,
        reply: @escaping @Sendable (Data?, Bool, String?, String?) -> Void
    ) {
        guard let preset = QualityPreset(rawValue: quality) else {
            return reply(nil, false, nil, "unknown quality preset \(quality)")
        }
        let reply = OptimizeReply(reply)
        // Waits while two cancelled searches are still draining, before this request's
        // watchdog starts: their own watchdogs bound the wait (#11, #42).
        guard let (cancellation, waited) = searches.start(id, reply) else { return reply.outOfTime() }
        defer { searches.end(id) }
        // The app's timeout runs from when it sent the request, so any wait comes off the
        // budget, and the request still ends within the budget plus the last step. With nothing
        // left the engine searches nothing, but still removes the metadata the policy removes.
        let waitedMilliseconds = Int(waited / .milliseconds(1))
        watched {
            do {
                // Never more than the watchdog allows for.
                let most = Int(budgetLimit / .milliseconds(1))
                let budget = UInt64(max(min(budgetMilliseconds, most) - waitedMilliseconds, 0))
                let options = OptimizeOptions(
                    quality: preset.engineQuality, timeBudgetMs: budget,
                    metadata: Self.metadata(removeLocation: removeLocation, keepOther: keepOtherMetadata)
                )
                Self.reply(try search(image, options, cancellation), reply.send)
            } catch {
                reply.send(nil, false, nil, Self.message(error))
            }
        }
    }

    public func cancelOptimize(id: UUID, reply: @escaping @Sendable () -> Void) {
        // Answered now: the engine returns only after the step it is in, which can take a second.
        // Until then the search stays under the watchdog, in `optimize` (#42), and a new search
        // may enter the engine beside it (#11).
        searches.cancel(id)?.outOfTime()
        reply()
    }

    public func optimizeFast(
        _ image: Data, removeLocation: Bool, keepOtherMetadata: Bool, reply: @escaping @Sendable (Data?, Bool, String?, String?) -> Void
    ) {
        watched {
            do {
                let metadata = Self.metadata(removeLocation: removeLocation, keepOther: keepOtherMetadata)
                Self.reply(try ScrunchEngine.optimizeFast(input: image, metadata: metadata), reply)
            } catch {
                reply(nil, false, nil, Self.message(error))
            }
        }
    }

    private static func metadata(removeLocation: Bool, keepOther: Bool) -> ScrunchEngine.MetadataPolicy {
        ScrunchEngine.MetadataPolicy(removeLocation: removeLocation, keepOther: keepOther)
    }

    /// Replies with the changed image and whether it has transparent pixels, or with why the
    /// image stays as it is (and `false`, as on errors: no image goes out). An HDR JPEG whose
    /// metadata was blanked comes with both: the image and the `hdr` or `hdrFlattened` reason.
    private static func reply(_ result: OptimizeResult, _ reply: @Sendable (Data?, Bool, String?, String?) -> Void) {
        let reason = ScrunchDecoderProtocol.UnchangedReason(result.report.unchangedReason)
        if result.report.changed {
            reply(result.bytes, result.transparent, [.hdr, .hdrFlattened].contains(reason) ? reason.rawValue : nil, nil)
        } else {
            reply(nil, false, reason.rawValue, nil)
        }
    }

    public func convert(
        _ image: Data, format: String, quality: String, removeLocation: Bool, keepOtherMetadata: Bool,
        reply: @escaping @Sendable (Data?, String?) -> Void
    ) {
        watched {
            guard let preset = QualityPreset(rawValue: quality) else {
                reply(nil, "unknown quality preset \(quality)")
                return
            }
            let target: ImageFormat
            switch ImageType(rawValue: format) {
            case .png: target = .png
            case .jpeg: target = .jpeg
            case nil:
                reply(nil, "unknown image format \(format)")
                return
            }
            do {
                let budget = UInt64(DecoderHelper.optimizerBudget / .milliseconds(1))
                let options = OptimizeOptions(
                    quality: preset.engineQuality, timeBudgetMs: budget,
                    metadata: Self.metadata(removeLocation: removeLocation, keepOther: keepOtherMetadata)
                )
                reply(try ScrunchEngine.convert(input: image, format: target, options: options), nil)
            } catch {
                reply(nil, Self.message(error))
            }
        }
    }

    public func decode(_ image: Data, reply: @escaping @Sendable (Data?, Int, Int, String?) -> Void) {
        watched {
            do {
                let decoded = try ScrunchEngine.decode(input: image)
                reply(decoded.rgba, Int(decoded.width), Int(decoded.height), nil)
            } catch {
                reply(nil, 0, 0, Self.message(error))
            }
        }
    }

    #if DEBUG
    public func crashForTesting(reply: @escaping @Sendable () -> Void) {
        fatalError("crash requested for testing")
    }

    /// Stalls in progress across every connection in this process.
    private static let stalls = Mutex(0)

    public func stallForTesting(seconds: Double, reply: @escaping @Sendable () -> Void) {
        watched {
            Self.stalls.withLock { $0 += 1 }
            Thread.sleep(forTimeInterval: seconds)
            Self.stalls.withLock { $0 -= 1 }
            reply()
        }
    }

    public func stallsInProgressForTesting(reply: @escaping @Sendable (Int) -> Void) {
        reply(Self.stalls.withLock { $0 })
    }

    public func processIDForTesting(reply: @escaping @Sendable (Int32) -> Void) {
        reply(getpid())
    }

    public func compressionsRunningForTesting(reply: @escaping @Sendable (Int) -> Void) {
        reply(Int(compressionsRunning()))
    }
    #endif

    /// Runs `work` on the calling thread, calling `onOverrun` if it is still running after
    /// `watchdog`. Every request runs here, so this also counts the requests in flight.
    private func watched(_ work: () -> Void) {
        idle.run {
            let overrun = DispatchWorkItem(block: onOverrun)
            let deadline = DispatchTime.now() + .nanoseconds(Int(watchdog / .nanoseconds(1)))
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: deadline, execute: overrun)
            work()
            overrun.cancel()
        }
    }

    private static func message(_ error: any Error) -> String {
        switch error {
        case let EngineError.InvalidPng(reason): return "not a valid PNG: \(reason)"
        case let EngineError.InvalidJpeg(reason): return "not a valid JPEG: \(reason)"
        case EngineError.UnsupportedFormat: return "not an image format Scrunch decodes"
        case let EngineError.ImageTooLarge(width, height): return "image is \(width)×\(height), too large"
        case let EngineError.CannotConvert(reason): return "cannot convert: \(reason)"
        default: return "engine error: \(error.localizedDescription)"
        }
    }
}

/// Counts the requests in flight, and calls `onIdle` each time the last one ends (#75). A
/// request ends after its reply went out, so `onIdle` never delays a reply.
private final class IdleTracker: Sendable {
    private let running = Mutex(0)
    private let onIdle: @Sendable () -> Void

    init(onIdle: @escaping @Sendable () -> Void) {
        self.onIdle = onIdle
    }

    func run(_ work: () -> Void) {
        running.withLock { $0 += 1 }
        work()
        let last = running.withLock {
            $0 -= 1
            return $0 == 0
        }
        if last { onIdle() }
    }
}

/// The `optimize` searches of one helper process, by request ID.
///
/// A cancelled search is answered at once, but its engine call ends only after the step it is
/// in: an oxipng compression runs to its end, up to a second or more later. Until then the
/// search is draining. A new search does not wait for one draining search: it enters the
/// engine at once, with all of its budget (#11). So that cancelled steps never pile up when
/// copies come fast, at most two cancelled steps drain at once, and a third search waits
/// until one of them ends. Two drain when a search that entered beside a draining one is
/// cancelled too (#42). The fast tier never waits here.
private final class Searches: @unchecked Sendable {
    /// How many cancels to keep for requests that have not arrived. A cancel is kept until its
    /// request arrives, so this holds only the cancels that came after their request ended or
    /// whose request never came, such as when its connection failed.
    static let earlyCancelsKept = 64

    private struct Search {
        let cancellation: Cancellation
        let reply: OptimizeReply
        /// Its engine call has started.
        var inEngine = false
    }

    /// Guards everything below, and wakes searches waiting for draining ones to end.
    private let condition = NSCondition()
    private var running: [UUID: Search] = [:]
    /// Cancels for requests not seen yet, oldest first.
    private var earlyCancels: [UUID] = []
    /// Draining searches: cancelled, and their engine call has not returned yet.
    private var draining: Set<UUID> = []
    /// How many draining searches a search may enter the engine beside.
    static let drainingAllowed = 1

    /// A request starts: waits while more than `drainingAllowed` searches are draining, then
    /// returns the cancellation for its engine call and how long it waited (zero when it did
    /// not); or nil when it was cancelled first, before it arrived or while it waited.
    func start(_ id: UUID, _ reply: OptimizeReply) -> (Cancellation, Duration)? {
        condition.withLock {
            if let index = earlyCancels.firstIndex(of: id) {
                earlyCancels.remove(at: index)
                return nil
            }
            let cancellation = Cancellation()
            running[id] = Search(cancellation: cancellation, reply: reply)
            var waited = Duration.zero
            if draining.count > Self.drainingAllowed {
                let arrived = ContinuousClock.now
                while draining.count > Self.drainingAllowed, running[id] != nil { condition.wait() }
                waited = ContinuousClock.now - arrived
            }
            guard running[id] != nil else { return nil }
            running[id]?.inEngine = true
            return (cancellation, waited)
        }
    }

    /// The request's engine call returned, or it never started one.
    func end(_ id: UUID) {
        condition.withLock {
            running[id] = nil
            if draining.remove(id) != nil { condition.broadcast() }
        }
    }

    /// Ends the request's search, and returns its reply to send; or keeps the cancel for when
    /// the request arrives.
    func cancel(_ id: UUID) -> OptimizeReply? {
        condition.withLock {
            guard let search = running.removeValue(forKey: id) else {
                earlyCancels.append(id)
                if earlyCancels.count > Self.earlyCancelsKept { earlyCancels.removeFirst() }
                return nil
            }
            search.cancellation.cancel()
            if search.inEngine { draining.insert(id) }
            // A search waiting to enter the engine wakes and returns.
            condition.broadcast()
            return search.reply
        }
    }
}

/// An `optimize` reply that goes out once: with the engine's result, or out of time when the
/// request is cancelled first (#42).
private final class OptimizeReply: Sendable {
    private let reply: Mutex<(@Sendable (Data?, Bool, String?, String?) -> Void)?>

    init(_ reply: @escaping @Sendable (Data?, Bool, String?, String?) -> Void) {
        self.reply = Mutex(reply)
    }

    @Sendable func send(_ data: Data?, _ transparent: Bool, _ reason: String?, _ error: String?) {
        let reply = self.reply.withLock { reply in
            defer { reply = nil }
            return reply
        }
        reply?(data, transparent, reason, error)
    }

    func outOfTime() {
        send(nil, false, ScrunchDecoderProtocol.UnchangedReason.outOfTime.rawValue, nil)
    }
}

extension ScrunchDecoderProtocol.UnchangedReason {
    /// The engine's reason; nil (the image changed) maps to already optimal.
    public init(_ engine: ScrunchEngine.UnchangedReason?) {
        switch engine {
        case .outOfTime: self = .outOfTime
        case .encodeFailed: self = .encodeFailed
        case .hdr: self = .hdr
        case .hdrFlattened: self = .hdrFlattened
        case .alreadyOptimal, nil: self = .alreadyOptimal
        }
    }
}

extension QualityPreset {
    /// The engine's quality for this preset; the engine owns the SSIMULACRA2 targets.
    public var engineQuality: Quality {
        switch self {
        case .lossless: return .lossless
        case .balanced: return .balanced
        case .smallest: return .smallest
        }
    }
}

/// The helper's `NSXPCListener.service()` delegate. Every connection shares one service, so
/// `cancelOptimize` on one connection reaches a search running for another (#28).
public final class DecoderListenerDelegate: NSObject, NSXPCListenerDelegate {
    private let service = DecoderService()

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        DecoderService.configure(connection, exporting: service)
        return true
    }
}
