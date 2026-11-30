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

    /// Runs `optimize` on `service` with the whole budget, and returns its reply.
    static func optimize(_ image: Data, on service: DecoderService) async -> (Data?, String?, String?) {
        await withCheckedContinuation { done in
            DispatchQueue.global().async {
                let budget = Int(DecoderHelper.optimizerBudget / .milliseconds(1))
                service.optimize(
                    image, quality: QualityPreset.smallest.rawValue, budgetMilliseconds: budget,
                    removeLocation: true, keepOtherMetadata: false
                ) {
                    done.resume(returning: ($0, $2, $3))
                }
            }
        }
    }

    @Test func cancelOptimizeEndsTheSearchInFlightButNoLaterOne() async throws {
        let service = DecoderService()
        let start = ContinuousClock.now
        async let search = Self.optimize(Fixture.screenshot, on: service)
        try await Task.sleep(for: .milliseconds(100))

        await withCheckedContinuation { done in service.cancelOptimize { done.resume() } }
        let (data, reason, error) = await search

        // Uncancelled, the search runs the whole budget.
        #expect(ContinuousClock.now - start < DecoderHelper.optimizerBudget / 2)
        #expect(data == nil && error == nil)
        #expect(reason == UnchangedReason.outOfTime.rawValue)
        let (later, _, _) = await Self.optimize(Fixture.compressible, on: service)
        #expect(later.map { $0.count < Fixture.compressible.count } == true)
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
