import Foundation

/// A repeating timer on the main actor. Injected so the watcher can be tested without real time.
@MainActor
public protocol PollTimer: AnyObject {
    func start(_ tick: @escaping @MainActor () -> Void)
    func stop()
}

/// `PollTimer` on the main queue. The leeway lets the system coalesce wake-ups to save energy.
@MainActor
public final class DispatchPollTimer: PollTimer {
    private let interval: DispatchTimeInterval
    private let leeway: DispatchTimeInterval
    private var timer: DispatchSourceTimer?

    public init(interval: DispatchTimeInterval = .milliseconds(300), leeway: DispatchTimeInterval = .milliseconds(100)) {
        self.interval = interval
        self.leeway = leeway
    }

    public func start(_ tick: @escaping @MainActor () -> Void) {
        stop()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: leeway)
        timer.setEventHandler { MainActor.assumeIsolated { tick() } }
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
/// One run at a time, across automatic mode and the hotkey (`RunGate`): a copy made during a
/// run is picked up by the first poll after it ends.
@MainActor
public final class ClipboardWatcher {
    public typealias Run = @MainActor (_ sourceApp: String?) async -> ClipboardOutcome

    private let timer: PollTimer
    private let gate: RunGate
    private let changeCount: @MainActor () -> Int
    private let canRead: @MainActor () -> Bool
    private let frontmostApp: @MainActor () -> String?
    private let run: Run
    private let onOutcome: @MainActor (ClipboardOutcome) -> Void
    private var lastSeen = 0
    private var inFlight: Task<Void, Never>?

    public private(set) var isRunning = false

    /// - Parameters:
    ///   - changeCount: the pasteboard's change count.
    ///   - canRead: whether macOS lets Scrunch read the clipboard; checked only after the
    ///     change count changed, before anything is read.
    ///   - frontmostApp: bundle ID of the frontmost app, taken as the app that copied.
    ///   - run: optimizes the clipboard; it must write nothing more once its task is cancelled.
    ///   - onOutcome: gets the outcome of each run that was not cancelled, and of a cancelled
    ///     run that had already replaced the image (#28).
    public init(
        timer: PollTimer,
        gate: RunGate,
        changeCount: @escaping @MainActor () -> Int,
        canRead: @escaping @MainActor () -> Bool = { true },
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

    /// Starts watching. What is on the clipboard already is left alone.
    public func start() {
        guard !isRunning else { return }
        isRunning = true
        lastSeen = changeCount()
        timer.start { [weak self] in self?.poll() }
    }

    /// Stops watching at once. A run in progress is cancelled and writes nothing more.
    public func stop() {
        guard isRunning else { return }
        isRunning = false
        timer.stop()
        inFlight?.cancel()
        inFlight = nil
    }

    private func poll() {
        guard !gate.isRunning else { return }
        let current = changeCount()
        guard current != lastSeen else { return }
        lastSeen = current
        guard canRead() else { return }
        let sourceApp = frontmostApp()
        let run = self.run
        inFlight = gate.start { [weak self] in
            let outcome = await run(sourceApp)
            let wrote = if case .replaced = outcome { true } else { false }
            guard let self, wrote || !Task.isCancelled else { return }
            inFlight = nil
            onOutcome(outcome)
        }
    }
}
