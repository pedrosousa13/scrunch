import Foundation
import ScrunchDecoderService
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
}
