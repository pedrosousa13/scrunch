import ScrunchCore
import Testing

/// The run lifecycle signal (#64): the glyph fill (#72) and the Shrinking capsule follow it.
@MainActor
@Suite struct RunGateTests {
    private final class Events {
        var all: [String] = []
    }

    private func makeGate() -> (RunGate, Events) {
        let events = Events()
        let gate = RunGate(onStart: { events.all.append("start") }, onEnd: { events.all.append("end") })
        return (gate, events)
    }

    @Test func aRunReportsItsStartAndEndOnceEach() async throws {
        let (gate, events) = makeGate()
        let (released, release) = AsyncStream.makeStream(of: Void.self)

        let task = try #require(gate.start { for await _ in released { break } })
        #expect(events.all == ["start"])
        #expect(gate.isRunning)

        release.yield()
        await task.value

        #expect(events.all == ["start", "end"])
        #expect(!gate.isRunning)
    }

    @Test func aCancelledRunReportsItsEndOnce() async throws {
        let (gate, events) = makeGate()
        // Never yields: the run waits until it is cancelled.
        let (never, continuation) = AsyncStream.makeStream(of: Void.self)

        let task = try #require(gate.start { for await _ in never {} })
        task.cancel()
        await task.value
        withExtendedLifetime(continuation) {}

        #expect(events.all == ["start", "end"])
        #expect(!gate.isRunning)
    }

    @Test func aStartDuringARunReportsNothing() async throws {
        let (gate, events) = makeGate()
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        let task = try #require(gate.start { for await _ in released { break } })

        #expect(gate.start {} == nil)
        #expect(events.all == ["start"])

        release.yield()
        await task.value
        #expect(events.all == ["start", "end"])
    }
}
