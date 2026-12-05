import ScrunchCore
import Synchronization
import Testing

@MainActor
final class FakePollTimer: PollTimer {
    private(set) var tick: (@Sendable () -> Void)?
    var isStarted: Bool { tick != nil }

    func start(_ tick: @escaping @Sendable () -> Void) { self.tick = tick }
    func stop() { tick = nil }
    func fire() { tick?() }
}

/// An optimizer run the test finishes by hand.
@MainActor
final class ControlledRun {
    private(set) var sourceApps: [String?] = []
    private(set) var sawCancellation = false
    /// What a cancelled run returns: `.replaced` when it wrote before it was cancelled.
    var outcomeWhenCancelled = ClipboardOutcome.cancelled
    private var pending: [CheckedContinuation<Void, Never>] = []

    func callAsFunction(_ sourceApp: String?) async -> ClipboardOutcome {
        sourceApps.append(sourceApp)
        await withCheckedContinuation { pending.append($0) }
        if Task.isCancelled {
            sawCancellation = true
            return outcomeWhenCancelled
        }
        return .unchanged(size: 1, reason: .alreadyOptimal)
    }

    func finish() {
        pending.forEach { $0.resume() }
        pending.removeAll()
    }
}

@MainActor
final class WatcherHarness {
    let timer = FakePollTimer()
    let run = ControlledRun()
    let gate = RunGate()
    /// The pasteboard, read on the timer's queue: here, whichever thread fires the tick.
    final class Clipboard: Sendable {
        let changeCount = Mutex(10)
    }
    let clipboard = Clipboard()
    var changeCount: Int {
        get { clipboard.changeCount.withLock { $0 } }
        set { clipboard.changeCount.withLock { $0 = newValue } }
    }
    /// While true, each access check waits until `releaseAccessChecks()`.
    var holdsAccessChecks = false
    private var heldAccessChecks: [CheckedContinuation<Void, Never>] = []
    var frontmostApp: String? = "com.apple.Preview"
    var canRead = true
    /// The access check stops the watcher, as the app does when it finds access denied.
    var stopsWhileCheckingAccess = false
    /// The access check stops the watcher and starts it again, once.
    var restartsWhileCheckingAccess = false
    private(set) var canReadChecks = 0
    private(set) var frontmostAppReads = 0
    private(set) var outcomes: [ClipboardOutcome] = []
    lazy var watcher = ClipboardWatcher(
        timer: timer,
        gate: gate,
        changeCount: { [clipboard] in clipboard.changeCount.withLock { $0 } },
        canRead: { [unowned self] in
            canReadChecks += 1
            if holdsAccessChecks { await withCheckedContinuation { heldAccessChecks.append($0) } }
            if stopsWhileCheckingAccess { stopWatcher() }
            if restartsWhileCheckingAccess {
                restartsWhileCheckingAccess = false
                restartWatcher()
            }
            return canRead
        },
        frontmostApp: { [unowned self] in
            frontmostAppReads += 1
            return frontmostApp
        },
        run: { [unowned self] in await run($0) },
        onOutcome: { [unowned self] in outcomes.append($0) }
    )

    private func stopWatcher() { watcher.stop() }

    private func restartWatcher() {
        watcher.stop()
        watcher.start()
    }

    /// Starts the watcher, and fires the first tick, which notes what is on the clipboard.
    func start() async {
        watcher.start()
        timer.fire()
        await settle()
    }

    func releaseAccessChecks() {
        holdsAccessChecks = false
        heldAccessChecks.forEach { $0.resume() }
        heldAccessChecks.removeAll()
    }

    /// Lets tasks the watcher started make progress.
    func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }
}

@MainActor
@Suite struct ClipboardWatcherTests {
    @Test func accessIsCheckedOnlyWhenTheClipboardChanged() async {
        let h = WatcherHarness()
        await h.start()

        h.timer.fire()
        #expect(h.canReadChecks == 0)

        h.changeCount += 1
        h.timer.fire()
        await h.settle()
        #expect(h.canReadChecks == 1)
        #expect(h.run.sourceApps.count == 1)
        h.run.finish()
        await h.settle()
    }

    @Test func aCopyIsNotReadWhenAccessIsDenied() async {
        let h = WatcherHarness()
        h.canRead = false
        await h.start()

        h.changeCount += 1
        h.timer.fire()
        await h.settle()

        #expect(h.run.sourceApps.isEmpty)
        #expect(h.frontmostAppReads == 0)
    }

    @Test func pollingAnUnchangedClipboardDoesNothing() async {
        let h = WatcherHarness()
        await h.start()

        h.timer.fire()
        h.timer.fire()
        await h.settle()

        #expect(h.run.sourceApps.isEmpty)
        #expect(h.frontmostAppReads == 0)
    }

    @Test func whatWasOnTheClipboardBeforeStartIsLeftAlone() async {
        let h = WatcherHarness()
        h.changeCount = 42
        await h.start()

        h.timer.fire()
        await h.settle()

        #expect(h.run.sourceApps.isEmpty)
    }

    @Test func aNewCopyRunsOnceWithTheFrontmostApp() async {
        let h = WatcherHarness()
        await h.start()

        h.changeCount += 1
        h.timer.fire()
        await h.settle()
        h.run.finish()
        await h.settle()
        h.timer.fire()
        await h.settle()

        #expect(h.run.sourceApps == ["com.apple.Preview"])
        #expect(h.outcomes == [.unchanged(size: 1, reason: .alreadyOptimal)])
    }

    @Test func aCopyDuringARunWaitsForItInsteadOfStartingASecond() async {
        let h = WatcherHarness()
        await h.start()
        h.changeCount += 1
        h.timer.fire()
        await h.settle()

        h.changeCount += 1
        h.frontmostApp = "com.example.Other"
        h.timer.fire()
        await h.settle()
        #expect(h.run.sourceApps.count == 1)

        h.run.finish()
        await h.settle()
        h.timer.fire()
        await h.settle()
        #expect(h.run.sourceApps == ["com.apple.Preview", "com.example.Other"])
    }

    @Test func stoppingCancelsTheRunAndStopsPolling() async {
        let h = WatcherHarness()
        await h.start()
        h.changeCount += 1
        h.timer.fire()
        await h.settle()

        h.watcher.stop()
        #expect(h.gate.isRunning)
        h.run.finish()
        await h.settle()

        #expect(!h.gate.isRunning)
        #expect(h.run.sawCancellation)
        #expect(h.outcomes.isEmpty)
        #expect(!h.timer.isStarted)
        #expect(!h.watcher.isRunning)
    }

    @Test func aWriteMadeBeforeStoppingIsStillReported() async {
        let h = WatcherHarness()
        h.run.outcomeWhenCancelled = .replaced(before: 100, after: 60)
        await h.start()
        h.changeCount += 1
        h.timer.fire()
        await h.settle()

        h.watcher.stop()
        h.run.finish()
        await h.settle()

        #expect(h.outcomes == [.replaced(before: 100, after: 60)])
    }

    /// The user's Cancel (#172) ends the run, and automatic mode goes on watching.
    @Test func cancellingTheRunKeepsWatching() async {
        let h = WatcherHarness()
        await h.start()
        h.changeCount += 1
        h.timer.fire()
        await h.settle()

        h.gate.cancel()
        h.run.finish()
        await h.settle()

        #expect(h.run.sawCancellation)
        #expect(h.outcomes.isEmpty)
        #expect(!h.gate.isRunning)
        #expect(h.watcher.isRunning && h.timer.isStarted)
    }

    /// A cancelled run that already wrote, the fast result or an HDR image with its metadata
    /// removed, ends with that write (#172).
    @Test(arguments: [
        ClipboardOutcome.replaced(before: 100, after: 60), .hdrMetadataRemoved(size: 100), .hdrFlattened(size: 100),
    ])
    func aWriteMadeBeforeCancelIsReported(_ written: ClipboardOutcome) async {
        let h = WatcherHarness()
        h.run.outcomeWhenCancelled = written
        await h.start()
        h.changeCount += 1
        h.timer.fire()
        await h.settle()

        h.gate.cancel()
        h.run.finish()
        await h.settle()

        #expect(h.outcomes == [written])
    }

    @Test func anAutomaticRunHoldsTheSharedGate() async {
        let h = WatcherHarness()
        await h.start()
        h.changeCount += 1
        h.timer.fire()
        await h.settle()

        #expect(h.gate.isRunning)
        #expect(h.gate.start {} == nil)

        h.run.finish()
        await h.settle()
        #expect(!h.gate.isRunning)
    }

    @Test func aCopyDuringAHotkeyRunWaitsForIt() async {
        let h = WatcherHarness()
        await h.start()
        let hotkeyRun = ControlledRun()
        h.gate.start { _ = await hotkeyRun(nil) }
        await h.settle()

        h.changeCount += 1
        h.timer.fire()
        await h.settle()
        #expect(h.run.sourceApps.isEmpty)

        hotkeyRun.finish()
        await h.settle()
        h.timer.fire()
        await h.settle()
        #expect(h.run.sourceApps == ["com.apple.Preview"])
    }

    @Test func aTickWhileACheckIsPendingStartsNoSecondCheck() async {
        let h = WatcherHarness()
        await h.start()

        h.holdsAccessChecks = true
        h.changeCount += 1
        h.timer.fire()
        await h.settle()
        h.changeCount += 1
        h.timer.fire()
        h.timer.fire()
        await h.settle()
        #expect(h.canReadChecks == 1)

        h.releaseAccessChecks()
        await h.settle()
        #expect(h.run.sourceApps == ["com.apple.Preview"])
        h.run.finish()
        await h.settle()
    }

    @Test func stoppingBeforeAChangedCountReachesTheMainActorStartsNoRun() async {
        let h = WatcherHarness()
        await h.start()

        h.changeCount += 1
        h.timer.fire()
        h.watcher.stop()
        await h.settle()

        #expect(h.canReadChecks == 0)
        #expect(h.run.sourceApps.isEmpty)
        #expect(!h.gate.isRunning)
    }

    @Test func aChangedCountFromBeforeARestartIsLeftAlone() async {
        let h = WatcherHarness()
        await h.start()

        h.changeCount += 1
        h.timer.fire()
        h.watcher.stop()
        h.watcher.start()
        await h.settle()
        h.timer.fire()
        await h.settle()

        #expect(h.canReadChecks == 0)
        #expect(h.run.sourceApps.isEmpty)
    }

    @Test func aHotkeyRunStartedWhileACheckIsPendingIsWaitedFor() async {
        let h = WatcherHarness()
        await h.start()

        h.holdsAccessChecks = true
        h.changeCount += 1
        h.timer.fire()
        await h.settle()
        let hotkeyRun = ControlledRun()
        h.gate.start { _ = await hotkeyRun(nil) }
        h.releaseAccessChecks()
        await h.settle()
        #expect(h.run.sourceApps.isEmpty)

        hotkeyRun.finish()
        await h.settle()
        h.timer.fire()
        await h.settle()
        #expect(h.run.sourceApps == ["com.apple.Preview"])
        h.run.finish()
        await h.settle()
    }

    @Test func aTickOffTheMainThreadStartsTheRunOnTheMainActor() async throws {
        let h = WatcherHarness()
        await h.start()
        let tick = try #require(h.timer.tick)

        h.changeCount += 1
        await Task.detached { tick() }.value
        await h.settle()

        #expect(h.run.sourceApps == ["com.apple.Preview"])
        h.run.finish()
        await h.settle()
    }

    @Test func stoppingWhileAccessIsCheckedStartsNoRun() async {
        let h = WatcherHarness()
        h.stopsWhileCheckingAccess = true
        await h.start()

        h.changeCount += 1
        h.timer.fire()
        await h.settle()

        #expect(h.canReadChecks == 1)
        #expect(h.run.sourceApps.isEmpty)
        #expect(!h.gate.isRunning)
    }

    @Test func aCopyMadeBeforeARestartDuringTheAccessCheckIsLeftAlone() async {
        let h = WatcherHarness()
        h.restartsWhileCheckingAccess = true
        await h.start()

        h.changeCount += 1
        h.timer.fire()
        await h.settle()
        h.timer.fire()
        await h.settle()

        #expect(h.canReadChecks == 1)
        #expect(h.run.sourceApps.isEmpty)
        #expect(!h.gate.isRunning)
        #expect(h.watcher.isRunning)
    }
}
