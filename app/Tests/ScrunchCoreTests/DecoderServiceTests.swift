import Foundation
import ScrunchDecoderProtocol
import ScrunchDecoderService
import ScrunchEngine
import Synchronization
import Testing

@Suite struct DecoderServiceTests {
    final class Overruns: Sendable {
        let count = Mutex(0)
        func record() { count.withLock { $0 += 1 } }
        var value: Int { count.withLock { $0 } }
    }

    /// Runs `optimize` on `service` with the whole budget, and returns its reply.
    static func optimize(
        _ image: Data, id: UUID = UUID(), quality: QualityPreset = .smallest,
        budget: Duration = DecoderHelper.optimizerBudget, on service: DecoderService
    ) async -> (Data?, String?, String?) {
        await withCheckedContinuation { done in
            DispatchQueue.global().async {
                let budget = Int(budget / .milliseconds(1))
                service.optimize(
                    image, id: id, quality: quality.rawValue, budgetMilliseconds: budget,
                    removeLocation: true, keepOtherMetadata: false
                ) {
                    done.resume(returning: ($0, $2, $3))
                }
            }
        }
    }

    /// Far longer than any delay before a cancel, as in the engine's cancel.rs: a search with
    /// this budget is still running when the cancel lands, however busy the machine.
    static let longBudget: Duration = .seconds(10)

    /// A service that gives a search up to `longBudget`, with a watchdog that allows for it.
    static func longSearches() -> DecoderService {
        DecoderService(watchdog: .seconds(30), budgetLimit: longBudget)
    }

    /// Cancels a search in flight on `service`, with `budget`. Returns how long the cancelled
    /// search took.
    static func cancelASearchInFlight(
        on service: DecoderService = DecoderService(), budget: Duration = DecoderHelper.optimizerBudget
    ) async throws -> Duration {
        let start = ContinuousClock.now
        let id = UUID()
        async let search = Self.optimize(Fixture.screenshot, id: id, budget: budget, on: service)
        try await Task.sleep(for: .milliseconds(100))

        await Self.cancel(id, on: service)
        let (data, reason, error) = await search
        let elapsed = ContinuousClock.now - start

        #expect(data == nil && error == nil)
        #expect(reason == UnchangedReason.outOfTime.rawValue)
        return elapsed
    }

    @Test func cancelOptimizeEndsTheSearchInFlightOutOfTime() async throws {
        _ = try await Self.cancelASearchInFlight(on: Self.longSearches(), budget: Self.longBudget)
    }

    static func cancel(_ id: UUID, on service: DecoderService) async {
        await withCheckedContinuation { done in service.cancelOptimize(id: id) { done.resume() } }
    }

    /// The cancel can reach the helper before its search, on its own connection (#42).
    /// Cancels a search before it arrives. Returns how long the search took.
    static func cancelASearchBeforeItArrives() async -> Duration {
        let service = DecoderService()
        let id = UUID()
        let image = Fixture.screenshot
        await Self.cancel(id, on: service)

        let start = ContinuousClock.now
        let (data, reason, error) = await Self.optimize(image, id: id, on: service)
        let elapsed = ContinuousClock.now - start

        #expect(data == nil && error == nil)
        #expect(reason == UnchangedReason.outOfTime.rawValue)
        return elapsed
    }

    @Test func aCancelThatArrivesBeforeItsSearchEndsItOutOfTime() async {
        _ = await Self.cancelASearchBeforeItArrives()
    }

    /// The cancel is kept for its own search, and another search runs without an error. What
    /// that other search finds within its budget is a timing test.
    @Test func aCancelBeforeItsSearchIsKeptForThatSearchAlone() async {
        let service = DecoderService()
        let cancelled = UUID()
        await Self.cancel(cancelled, on: service)

        #expect(await Self.optimize(Fixture.compressible, on: service).2 == nil)
        #expect(await Self.optimize(Fixture.compressible, id: cancelled, on: service).1 == UnchangedReason.outOfTime.rawValue)
    }

    /// A search right after a cancelled one, while the cancelled one's compression runs on in
    /// the engine (#11). Returns the later search's reply: the result, the unchanged reason and
    /// the error.
    static func searchAfterACancelledSearch() async throws -> (Data?, String?, String?) {
        let service = DecoderService()
        let (image, id) = (Fixture.noise, UUID())
        let left = Overruns()  // Counts the cancelled search's `optimize` call returning.
        DispatchQueue.global().async {
            service.optimize(
                image, id: id, quality: QualityPreset.lossless.rawValue, budgetMilliseconds: 1000,
                removeLocation: true, keepOtherMetadata: false
            ) { _, _, _, _ in }
            left.record()
        }
        // Decoding takes about 0.1 s, then one compression about 1.2 s.
        try await Task.sleep(for: .milliseconds(250))
        await Self.cancel(id, on: service)
        #expect(left.value == 0)

        // The later search does not wait for the cancelled one to finish draining. Whether it
        // returns first depends on the machine's speed; the held engine below shows it
        // without a race (`aSearchDoesNotWaitForACancelledSearchToDrain`).
        return await Self.optimize(Fixture.compressible, on: service)
    }

    /// An engine for `DecoderService` whose searches the test holds in the engine until it lets
    /// them go. It records each search's budget, and answers every search with its input,
    /// unchanged.
    final class HeldEngine: @unchecked Sendable {
        private let lock = NSLock()
        private var gates: [Data: DispatchSemaphore] = [:]
        private var budgets: [Data: UInt64] = [:]

        /// Searches of `image` stay in the engine until `release(image)`.
        func hold(_ image: Data) { lock.withLock { gates[image] = DispatchSemaphore(value: 0) } }

        func release(_ image: Data) { lock.withLock { gates[image] }?.signal() }

        /// The budget a search of `image` entered the engine with; nil until one entered.
        func budget(of image: Data) -> UInt64? { lock.withLock { budgets[image] } }

        func search(_ image: Data, _ options: OptimizeOptions, _: Cancellation) -> OptimizeResult {
            let gate = lock.withLock {
                budgets[image] = options.timeBudgetMs
                return gates[image]
            }
            gate?.wait()
            let report = OptimizeReport(
                inputSize: UInt64(image.count), outputSize: UInt64(image.count), format: .png, score: 100,
                changed: false, unchangedReason: .alreadyOptimal, content: nil)
            return OptimizeResult(bytes: image, report: report, transparent: false)
        }

        /// Waits until a search of `image` is in the engine, for up to 10 s. False if none came.
        func untilEntered(_ image: Data) async throws -> Bool {
            let giveUp = ContinuousClock.now + .seconds(10)
            while budget(of: image) == nil {
                guard ContinuousClock.now < giveUp else { return false }
                try await Task.sleep(for: .milliseconds(5))
            }
            return true
        }
    }

    /// A service over `engine`, whose watchdog outlasts any search the test holds.
    static func service(over engine: HeldEngine) -> DecoderService {
        DecoderService(watchdog: .seconds(60), search: engine.search)
    }

    /// Distinct images, to tell the held engine's searches apart.
    static func image(_ name: String) -> Data { Data(name.utf8) }

    /// Starts a search of `image` on `service` that `engine` holds, waits until it is in the
    /// engine, then cancels it. Returns its reply.
    static func cancelAHeldSearch(_ image: Data, id: UUID = UUID(), engine: HeldEngine, on service: DecoderService)
        async throws -> (Data?, String?, String?)
    {
        engine.hold(image)
        async let search = Self.optimize(image, id: id, on: service)
        try #require(try await engine.untilEntered(image))
        await Self.cancel(id, on: service)
        return await search
    }

    /// A later search enters the engine while a cancelled one is draining there (#11), with all
    /// of its budget.
    @Test func aSearchDoesNotWaitForACancelledSearchToDrain() async throws {
        let engine = HeldEngine()
        let service = Self.service(over: engine)
        let (cancelled, later) = (Self.image("cancelled"), Self.image("later"))
        #expect(try await Self.cancelAHeldSearch(cancelled, engine: engine, on: service).1 == UnchangedReason.outOfTime.rawValue)

        let laterSearch = Task { await Self.optimize(later, budget: .milliseconds(800), on: service) }
        let entered = try await engine.untilEntered(later)
        engine.release(cancelled)
        _ = await laterSearch.value

        #expect(entered)
        #expect(engine.budget(of: later) == 800)
    }

    /// Two searches cancelled while in the engine, then a third: it enters only once one of the
    /// two has finished draining, so that at most two cancelled searches drain at once (#11).
    /// The time it waited comes off its budget, as the app's request timeout runs from when it
    /// sent the request (#42). Returns the engine, the third search's image and whether it
    /// entered the engine while both cancelled searches were still there.
    static func searchWhileTwoCancelledSearchesDrain(
        budget: Duration, waiting wait: Duration
    ) async throws -> (HeldEngine, Data, Bool) {
        let engine = HeldEngine()
        let service = Self.service(over: engine)
        let (first, second, third) = (Self.image("first"), Self.image("second"), Self.image("third"))
        _ = try await Self.cancelAHeldSearch(first, engine: engine, on: service)
        _ = try await Self.cancelAHeldSearch(second, engine: engine, on: service)

        let thirdSearch = Task { await Self.optimize(third, budget: budget, on: service) }
        try await Task.sleep(for: wait)
        let enteredEarly = engine.budget(of: third) != nil
        engine.release(first)
        #expect(try await engine.untilEntered(third))
        _ = await thirdSearch.value
        engine.release(second)
        return (engine, third, enteredEarly)
    }

    @Test func aSearchWaitsWhileTwoCancelledSearchesAreInTheEngine() async throws {
        let (_, _, enteredEarly) = try await Self.searchWhileTwoCancelledSearchesDrain(
            budget: .seconds(1), waiting: .milliseconds(100))
        #expect(!enteredEarly)
    }

    /// The engine lets the first step of a kind end up to its slack past the budget (#40); the
    /// app's margin past the budget must be longer, or such a step would time out.
    @Test func theLastStepMarginIsLongerThanTheEnginesSlack() {
        #expect(DecoderHelper.lastStepMargin > .milliseconds(lastStepSlackMs()))
    }

    @Test func anHDRImageKeepsItsReasonOverXPC() {
        #expect(ScrunchDecoderProtocol.UnchangedReason(ScrunchEngine.UnchangedReason.hdr) == .hdr)
    }

    /// Calls `request` on a background thread and returns once the service's call has
    /// returned: by then the request has ended, and the idle countdown has started (#75).
    static func untilReturned(_ request: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { done in
            DispatchQueue.global().async {
                request()
                done.resume()
            }
        }
    }

    /// A service whose idle exit, after five minutes on `clock`, the test counts in `exits`.
    static func idleService(_ clock: TestClock, _ exits: Overruns, over engine: HeldEngine = HeldEngine())
        -> DecoderService
    {
        DecoderService(
            watchdog: .seconds(60), search: engine.search, idleTimeout: .seconds(300), idleClock: clock,
            onIdle: exits.record)
    }

    static func decode(on service: DecoderService) async {
        await untilReturned { service.decode(Fixture.minimal) { _, _, _, _ in } }
    }

    /// Starts a search that `engine` holds, and returns once it is in the engine.
    static func heldSearch(_ image: Data, engine: HeldEngine, on service: DecoderService) async throws
        -> Task<Void, Never>
    {
        engine.hold(image)
        let search = Task {
            await untilReturned {
                service.optimize(
                    image, id: UUID(), quality: QualityPreset.balanced.rawValue, budgetMilliseconds: 1000,
                    removeLocation: true, keepOtherMetadata: false
                ) { _, _, _, _ in }
            }
        }
        try #require(try await engine.untilEntered(image))
        return search
    }

    /// Waits until the helper has exited `count` times, for up to 10 s. False if it did not.
    static func untilExited(_ exits: Overruns, count: Int = 1) async throws -> Bool {
        let giveUp = ContinuousClock.now + .seconds(10)
        while exits.value < count {
            guard ContinuousClock.now < giveUp else { return false }
            try await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    /// Gives a countdown that should not fire a moment to fire anyway, so a wrong exit shows.
    static func settle() async throws { try await Task.sleep(for: .milliseconds(50)) }

    @Test func theHelperExitsFiveMinutesAfterTheLastRequestEnds() async throws {
        let (clock, exits) = (TestClock(), Overruns())
        let service = Self.idleService(clock, exits)
        await Self.decode(on: service)
        await clock.untilSomethingSleeps()

        clock.advance(by: .seconds(299))
        try await Self.settle()
        #expect(exits.value == 0)

        clock.advance(by: .seconds(1))
        #expect(try await Self.untilExited(exits))
    }

    @Test func theHelperDoesNotExitWhileARequestIsInFlight() async throws {
        let (clock, exits, engine) = (TestClock(), Overruns(), HeldEngine())
        let service = Self.idleService(clock, exits, over: engine)
        let held = Self.image("held")
        let search = try await Self.heldSearch(held, engine: engine, on: service)

        clock.advance(by: .seconds(600))
        try await Self.settle()
        #expect(exits.value == 0)

        engine.release(held)
        await search.value
        await clock.untilSomethingSleeps()
        clock.advance(by: .seconds(300))
        #expect(try await Self.untilExited(exits))
    }

    /// A request four minutes in starts the five minutes again from its end.
    @Test func aRequestBeforeTheTimeoutStartsTheCountdownAgain() async throws {
        let (clock, exits) = (TestClock(), Overruns())
        let service = Self.idleService(clock, exits)
        await Self.decode(on: service)
        await clock.untilSomethingSleeps()
        clock.advance(by: .seconds(240))

        await Self.decode(on: service)
        await clock.untilSomethingSleeps()
        clock.advance(by: .seconds(240))
        try await Self.settle()
        #expect(exits.value == 0)

        clock.advance(by: .seconds(60))
        #expect(try await Self.untilExited(exits))
        try await Self.settle()
        #expect(exits.value == 1)
    }

    /// A decode that ends while a search is still in the engine starts no countdown; the
    /// search's end does.
    @Test func overlappingRequestsStartTheCountdownOnlyWhenTheLastOneEnds() async throws {
        let (clock, exits, engine) = (TestClock(), Overruns(), HeldEngine())
        let service = Self.idleService(clock, exits, over: engine)
        let held = Self.image("held")
        let search = try await Self.heldSearch(held, engine: engine, on: service)

        await Self.decode(on: service)
        clock.advance(by: .seconds(600))
        try await Self.settle()
        #expect(exits.value == 0)

        engine.release(held)
        await search.value
        await clock.untilSomethingSleeps()
        clock.advance(by: .seconds(300))
        #expect(try await Self.untilExited(exits))
    }
}

/// The tests above that depend on a budget, a timeout or the watchdog. A Swift timing test lives
/// in a suite whose name ends in `TimingTests`: scripts/test.sh skips those suites in the main
/// run and runs them only in its Timing step.
@Suite struct DecoderServiceTimingTests {
    typealias Overruns = DecoderServiceTests.Overruns

    @Test func theWatchdogFiresWhenARequestRunsPastItsDeadline() async {
        let overruns = Overruns()
        let service = DecoderService(watchdog: .milliseconds(50), onOverrun: overruns.record)

        await withCheckedContinuation { done in
            service.stallForTesting(seconds: 0.3) { done.resume() }
        }

        #expect(overruns.value == 1)
    }

    @Test func theWatchdogStaysQuietForARequestThatFinishesInTime() async throws {
        let overruns = Overruns()
        let service = DecoderService(watchdog: .milliseconds(200), onOverrun: overruns.record)

        await withCheckedContinuation { done in
            service.decode(Fixture.minimal) { _, _, _, _ in done.resume() }
        }
        try await Task.sleep(for: .milliseconds(400))

        #expect(overruns.value == 0)
    }

    /// A cancelled search is answered at once, but its last step runs on in the helper; the
    /// watchdog still ends the helper if that step runs too long (#42).
    @Test func theWatchdogStillWatchesACancelledSearchUntilItsStepEnds() async throws {
        let overruns = Overruns()
        let service = DecoderService(watchdog: .milliseconds(400), onOverrun: overruns.record)
        let (image, id) = (Fixture.noise, UUID())
        async let search = DecoderServiceTests.optimize(image, id: id, quality: .lossless, on: service)
        // Decoding takes about 0.1 s; the compression runs past the watchdog.
        try await Task.sleep(for: .milliseconds(250))

        await DecoderServiceTests.cancel(id, on: service)
        #expect(await search.1 == UnchangedReason.outOfTime.rawValue)
        try await Task.sleep(for: .milliseconds(1000))

        #expect(overruns.value == 1)
    }

    /// Uncancelled, the search runs the whole budget. A later search is not cancelled: within
    /// its budget it finds a smaller image.
    @Test func cancelOptimizeEndsTheSearchInFlightEarlyButNoLaterOne() async throws {
        let service = DecoderService()
        #expect(try await DecoderServiceTests.cancelASearchInFlight(on: service) < DecoderHelper.optimizerBudget / 2)

        let (later, _, _) = await DecoderServiceTests.optimize(Fixture.compressible, on: service)
        #expect(later.map { $0.count < Fixture.compressible.count } == true)
    }

    @Test func aCancelDuringASearchLeavesAnotherSearchRunning() async throws {
        let service = DecoderService()
        let (cancelled, other) = (UUID(), UUID())
        let image = Fixture.screenshot
        async let first = DecoderServiceTests.optimize(image, id: cancelled, on: service)
        async let second = DecoderServiceTests.optimize(image, id: other, on: service)
        try await Task.sleep(for: .milliseconds(100))

        await DecoderServiceTests.cancel(cancelled, on: service)

        #expect(await first.1 == UnchangedReason.outOfTime.rawValue)
        let (data, _, error) = await second
        #expect(error == nil)
        #expect(data.map { $0.count < image.count } == true)
    }

    @Test func aCancelBeforeItsSearchLeavesAnotherSearchToFindASmallerImage() async {
        let service = DecoderService()
        await DecoderServiceTests.cancel(UUID(), on: service)

        let (data, _, error) = await DecoderServiceTests.optimize(Fixture.compressible, on: service)
        #expect(error == nil)
        #expect(data.map { $0.count < Fixture.compressible.count } == true)
    }

    /// The cancel lands 250 ms in, during a compression of about a second. The later search does
    /// not wait for it, so it has its whole budget and finds a smaller image on every run (#11).
    @Test func aSearchAfterACancelledSearchFindsASmallerImage() async throws {
        let (data, _, error) = try await DecoderServiceTests.searchAfterACancelledSearch()
        #expect(error == nil)
        #expect(data.map { $0.count < Fixture.compressible.count } == true)
        #expect(data?.starts(with: pngSignature) == true)
    }

    /// The third search's wait counts only from when it reaches the queue, which on a busy Mac
    /// can be well after the test starts it: so how much of the 300 ms it waited depends on the
    /// machine.
    @Test func theWaitForACancelledSearchComesOffTheBudget() async throws {
        let (engine, third, _) = try await DecoderServiceTests.searchWhileTwoCancelledSearchesDrain(
            budget: .seconds(1), waiting: .milliseconds(300))
        let budget = try #require(engine.budget(of: third))
        #expect(budget <= 700)
    }

    @Test func aCancelThatArrivesBeforeItsSearchEndsItWithoutSearching() async {
        // Uncancelled, the search runs the whole budget; this one does not start.
        #expect(await DecoderServiceTests.cancelASearchBeforeItArrives() < DecoderHelper.optimizerBudget / 2)
    }
}
