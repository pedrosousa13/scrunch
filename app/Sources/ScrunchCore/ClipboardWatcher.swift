import Foundation
import Synchronization

/// A repeating timer, started and stopped on the main actor. Its tick runs on the timer's own
/// queue. Injected so the watcher can be tested without real time.
@MainActor
public protocol PollTimer: AnyObject {
    func start(_ tick: @escaping @Sendable () -> Void)
    func stop()
}

extension PollTimer {
    /// Starts a timer whose queue is the main queue, with a tick on the main actor.
    public func startOnMainActor(_ tick: @escaping @MainActor () -> Void) {
        start { MainActor.assumeIsolated { tick() } }
    }
}

/// `PollTimer` on a dispatch queue, the main queue by default. The leeway lets the system
/// coalesce wake-ups to save energy.
@MainActor
public final class DispatchPollTimer: PollTimer {
    private let interval: DispatchTimeInterval
    private let leeway: DispatchTimeInterval
    private let queue: DispatchQueue
    private var timer: DispatchSourceTimer?

    public init(
        interval: DispatchTimeInterval = .milliseconds(300), leeway: DispatchTimeInterval = .milliseconds(100),
        queue: DispatchQueue = .main
    ) {
        self.interval = interval
        self.leeway = leeway
        self.queue = queue
    }

    public func start(_ tick: @escaping @Sendable () -> Void) {
        stop()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: leeway)
        timer.setEventHandler(handler: tick)
        timer.resume()
        self.timer = timer
    }

    public func stop() {
        timer?.cancel()
        timer = nil
    }
}

/// Automatic mode. macOS posts no notification when the clipboard changes, so the watcher polls
/// the change count. A poll compares one integer; nothing is read unless the count changed.
/// The timer ticks on the pasteboard's queue and reads the count there, so an idle tick wakes
/// only that thread, never the main thread, and never waits on a write in progress: the tick
/// runs after it. Only a changed count hops to the main actor, and no new hop starts while the
/// last one is still being checked.
/// One run at a time, across automatic mode and the hotkey (`RunGate`): a copy made during a
/// run is picked up by the first poll after it ends.
@MainActor
public final class ClipboardWatcher {
    public typealias Run = @MainActor (_ sourceApp: String?) async -> ClipboardOutcome

    /// What a tick on the timer's queue shares with the main actor.
    private final class Shared: Sendable {
        let polling = Mutex(Polling())
    }

    private struct Polling {
        /// Changes at each `stop()`, so a tick or a hop from before it is ignored.
        var generation = 0
        /// The change count last acted on; nil until the first tick after `start()` reads it.
        var lastSeen: Int?
        /// A changed count is on its way to the main actor, or being checked there.
        var checking = false
    }

    private let timer: PollTimer
    private let gate: RunGate
    private let changeCount: @Sendable () -> Int
    private let canRead: @MainActor () async -> Bool
    private let frontmostApp: @MainActor () -> String?
    private let run: Run
    private let onOutcome: @MainActor (ClipboardOutcome) -> Void
    private let shared = Shared()
    private var inFlight: Task<Void, Never>?
    /// The main actor's check of a changed count, while it is pending: the access check, then
    /// the start of the run.
    private var pendingCheck: Task<Void, Never>?

    public private(set) var isRunning = false

    /// - Parameters:
    ///   - timer: ticks on the queue where `changeCount` may read the pasteboard.
    ///   - changeCount: the pasteboard's change count, read on the timer's queue.
    ///   - canRead: whether macOS lets Scrunch read the clipboard; checked only after the
    ///     change count changed, before anything is read.
    ///   - frontmostApp: bundle ID of the frontmost app, taken as the app that copied.
    ///   - run: optimizes the clipboard; it must write nothing more once its task is cancelled.
    ///   - onOutcome: gets the outcome of each run that was not cancelled, and of a cancelled
    ///     run that had already written the clipboard (#28, #172).
    public init(
        timer: PollTimer,
        gate: RunGate,
        changeCount: @escaping @Sendable () -> Int,
        canRead: @escaping @MainActor () async -> Bool,
        frontmostApp: @escaping @MainActor () -> String?,
        run: @escaping Run,
        onOutcome: @escaping @MainActor (ClipboardOutcome) -> Void
    ) {
        self.timer = timer
        self.gate = gate
        self.changeCount = changeCount
        self.canRead = canRead
        self.frontmostApp = frontmostApp
        self.run = run
        self.onOutcome = onOutcome
    }

    /// Starts watching. What is on the clipboard already is left alone: the first tick only
    /// notes the change count.
    public func start() {
        guard !isRunning else { return }
        isRunning = true
        let generation = shared.polling.withLock { $0.generation }
        let changeCount = self.changeCount
        timer.start { [weak self, shared] in
            let current = changeCount()
            let changed = shared.polling.withLock { polling in
                guard polling.generation == generation else { return false }
                guard let lastSeen = polling.lastSeen else {
                    polling.lastSeen = current
                    return false
                }
                guard current != lastSeen, !polling.checking else { return false }
                polling.checking = true
                return true
            }
            guard changed else { return }
            Task { @MainActor [weak self] in self?.changeCountChanged(current, generation: generation) }
        }
    }

    /// Stops watching at once. A run in progress is cancelled and writes nothing more.
    public func stop() {
        guard isRunning else { return }
        isRunning = false
        timer.stop()
        shared.polling.withLock { $0 = Polling(generation: $0.generation + 1) }
        inFlight?.cancel()
        inFlight = nil
        pendingCheck?.cancel()
        pendingCheck = nil
    }

    /// A tick found a new change count. A `stop()` since, even with a `start()` after it, wins.
    private func changeCountChanged(_ current: Int, generation: Int) {
        guard shared.polling.withLock({ $0.generation }) == generation else { return }
        pendingCheck = Task { [weak self] in
            guard let self else { return }
            await changeCountArrived(current)
            guard !Task.isCancelled else { return }
            pendingCheck = nil
            shared.polling.withLock { $0.checking = false }
        }
    }

    /// The change count of a tick arrived: when it changed and access allows, starts a run.
    /// A `stop()` or a run started meanwhile wins, during the access check too.
    private func changeCountArrived(_ current: Int) async {
        guard !gate.isRunning else { return }
        let canRead = await canRead()
        guard !Task.isCancelled, !gate.isRunning else { return }
        shared.polling.withLock { $0.lastSeen = current }
        guard canRead else { return }
        let sourceApp = frontmostApp()
        let run = self.run
        inFlight = gate.start { [weak self] in
            let outcome = await run(sourceApp)
            let wrote = switch outcome {
            case .replaced, .filesReplaced, .hdrMetadataRemoved, .hdrFlattened: true
            default: false
            }
            guard let self, wrote || !Task.isCancelled else { return }
            inFlight = nil
            onOutcome(outcome)
        }
    }
}
