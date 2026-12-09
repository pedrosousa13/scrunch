import ScrunchCore
import Testing

/// How long the result capsule stays: about 2 seconds, held while the pointer, VoiceOver focus or
/// a minus-button step (#116) is on it, and the time starts again once it is let go.
@MainActor
@Suite struct CapsuleTimeoutTests {
    private let clock = TestClock()

    @Test func theCapsuleGoesAfterItsTime() async {
        let (timeout, ended) = makeTimeout()

        timeout.restart()
        await clock.untilSomethingSleeps()
        clock.advance(by: .milliseconds(1999))
        await settle()
        #expect(ended.count == 0)
        clock.advance(by: .milliseconds(1))
        await until { ended.count == 1 }

        #expect(ended.count == 1)
    }

    /// A step of the minus button takes about 3 s on a 12 MP photo: the capsule must still show
    /// when its new size comes, and stay its full time after it.
    @Test func aDownscaleStepHoldsTheCapsuleAndItsTimeStartsAgainAfterTheStep() async {
        let (timeout, ended) = makeTimeout()
        timeout.restart()
        await clock.untilSomethingSleeps()
        clock.advance(by: .seconds(1))

        timeout.hold(.downscale, true)
        clock.advance(by: .seconds(4))
        await settle()
        #expect(ended.count == 0)

        timeout.hold(.downscale, false)
        timeout.restart()
        await clock.untilSomethingSleeps()
        clock.advance(by: .milliseconds(1999))
        await settle()
        #expect(ended.count == 0)
        clock.advance(by: .milliseconds(1))
        await until { ended.count == 1 }

        #expect(ended.count == 1)
    }

    /// The Fit under menu (#121) is open: the capsule must not fade under it, however long the
    /// user takes to pick a size.
    @Test func anOpenFitUnderMenuHoldsTheCapsule() async {
        let (timeout, ended) = makeTimeout()
        timeout.restart()
        await clock.untilSomethingSleeps()

        timeout.hold(.menu, true)
        clock.advance(by: .seconds(10))
        await settle()
        #expect(ended.count == 0)

        timeout.hold(.menu, false)
        timeout.restart()
        await clock.untilSomethingSleeps()
        clock.advance(by: .seconds(2))
        await until { ended.count == 1 }

        #expect(ended.count == 1)
    }

    /// Each hold is its own: the pointer leaving during a step does not let the capsule go.
    @Test func theCapsuleStaysWhileAnyHoldIsOn() async {
        let (timeout, ended) = makeTimeout()
        timeout.hold(.pointer, true)
        timeout.hold(.downscale, true)

        timeout.hold(.pointer, false)
        timeout.restart()
        clock.advance(by: .seconds(10))
        await settle()

        #expect(timeout.isHeld)
        #expect(ended.count == 0)
    }

    @Test func cancelStopsTheTime() async {
        let (timeout, ended) = makeTimeout()
        timeout.restart()
        await clock.untilSomethingSleeps()

        timeout.cancel()
        clock.advance(by: .seconds(10))
        await settle()

        #expect(ended.count == 0)
    }

    private final class Ended {
        var count = 0
    }

    private func makeTimeout() -> (CapsuleTimeout, Ended) {
        let timeout = CapsuleTimeout(clock: clock)
        let ended = Ended()
        timeout.onTimeout = { ended.count += 1 }
        return (timeout, ended)
    }

    private func until(_ condition: () -> Bool) async {
        for _ in 0..<10_000 where !condition() { await Task.yield() }
    }

    /// Lets every woken task run.
    private func settle() async {
        for _ in 0..<100 { await Task.yield() }
    }
}
