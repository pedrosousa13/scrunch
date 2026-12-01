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

    /// At most one cancelled step runs on at a time, however fast copies come: a new search
    /// waits until the cancelled one has left the engine (#42). Returns the later search's
    /// reply: the result, the unchanged reason and the error.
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

        let later = await Self.optimize(Fixture.compressible, on: service)

        #expect(left.value == 1)
        return later
    }

    /// The engine lets the first step of a kind end up to its slack past the budget (#40); the
    /// app's margin past the budget must be longer, or such a step would time out.
    @Test func theLastStepMarginIsLongerThanTheEnginesSlack() {
        #expect(DecoderHelper.lastStepMargin > .milliseconds(lastStepSlackMs()))
    }

    @Test func anHDRImageKeepsItsReasonOverXPC() {
        #expect(ScrunchDecoderProtocol.UnchangedReason(ScrunchEngine.UnchangedReason.hdr) == .hdr)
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

    /// The cancelled search must still be in the engine when the later one arrives: the cancel
    /// lands 250 ms in, during a compression of about 1.2 s.
    @Test func aSearchWaitsUntilACancelledSearchHasLeftTheEngine() async throws {
        let (data, reason, error) = try await DecoderServiceTests.searchAfterACancelledSearch()
        // The wait comes off its budget, so how much time the later search has left depends on
        // the machine: it ends with a smaller image, or out of time, and never fails.
        #expect(error == nil)
        if let data {
            #expect(data.count < Fixture.compressible.count)
            #expect(data.starts(with: pngSignature))
        } else {
            #expect(reason == UnchangedReason.outOfTime.rawValue)
        }
    }

    @Test func aCancelThatArrivesBeforeItsSearchEndsItWithoutSearching() async {
        // Uncancelled, the search runs the whole budget; this one does not start.
        #expect(await DecoderServiceTests.cancelASearchBeforeItArrives() < DecoderHelper.optimizerBudget / 2)
    }

    /// The wait for a cancelled search counts against the waiting search's budget, as the app's
    /// request timeout does, so the request still ends within the budget plus the last step
    /// (#42). Here the wait, about a second, outlasts the whole budget. A timing test: on a busy
    /// Mac the cancel can reach the search before its compression starts, and the wait is short.
    @Test func theWaitForACancelledSearchComesOffTheBudget() async throws {
        let service = DecoderService()
        let (image, id) = (Fixture.noise, UUID())
        async let cancelled = DecoderServiceTests.optimize(image, id: id, quality: .lossless, on: service)
        // Decoding takes about 0.1 s, then one compression about 1.2 s.
        try await Task.sleep(for: .milliseconds(250))
        await DecoderServiceTests.cancel(id, on: service)
        _ = await cancelled

        let (data, reason, error) = await DecoderServiceTests.optimize(
            Fixture.compressible, quality: .lossless, budget: .milliseconds(300), on: service)

        #expect(data == nil && error == nil)
        #expect(reason == UnchangedReason.outOfTime.rawValue)
    }

    /// The wait for the cancelled search comes off the later one's budget, so the later one
    /// has a result only when the cancelled step ends well within the budget.
    @Test func aSearchAfterACancelledSearchStillHasTimeForAResult() async throws {
        let (later, _, _) = try await DecoderServiceTests.searchAfterACancelledSearch()
        #expect(later.map { $0.count < Fixture.compressible.count } == true)
    }
}
