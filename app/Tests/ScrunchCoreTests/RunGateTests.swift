import Foundation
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

    // MARK: Cancel (#172)

    @Test func cancelEndsTheRunInProgressAndReportsItsEndOnce() async throws {
        let (gate, events) = makeGate()
        // Never yields: the run waits until it is cancelled.
        let (never, continuation) = AsyncStream.makeStream(of: Void.self)
        let task = try #require(gate.start { for await _ in never {} })

        gate.cancel()
        await task.value
        withExtendedLifetime(continuation) {}

        #expect(events.all == ["start", "end"])
        #expect(!gate.isRunning)
    }

    @Test func cancelWithNoRunInProgressDoesNothing() async throws {
        let (gate, events) = makeGate()
        let task = try #require(gate.start {})
        await task.value

        gate.cancel()

        #expect(events.all == ["start", "end"])
        #expect(gate.start {} != nil)
    }

    /// Starts a clipboard run on `gate` over `engine`, as the hotkey does, and cancels it once
    /// the engine says so. Returns the run's outcome.
    private func cancelARun(
        on gate: RunGate, pasteboard: FakePasteboard, engine: TwoTierEngine, cancelWhen started: AsyncStream<Void>
    ) async throws -> ClipboardOutcome {
        let optimizer = ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy())
        let outcome = OutcomeBox()
        let task = try #require(gate.start { outcome.value = await optimizer.run(quality: .balanced) })
        for await _ in started { break }
        gate.cancel()
        await task.value
        return try #require(outcome.value)
    }

    @MainActor private final class OutcomeBox {
        var value: ClipboardOutcome?
    }

    @Test func cancelBeforeTheFastWriteKeepsTheOriginal() async throws {
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let (fast, started) = AsyncStream.makeStream(of: Void.self)
        let engine = TwoTierEngine(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false), duringFast: {
            started.yield()
            try? await Task.sleep(for: .seconds(60))
        })

        let outcome = try await cancelARun(on: RunGate(), pasteboard: pasteboard, engine: engine, cancelWhen: fast)

        #expect(outcome == .cancelled)
        #expect(await pasteboard.png == pngBytes(100))
        #expect(await pasteboard.writeCount == 0)
    }

    @Test func cancelAfterTheFastWriteKeepsTheFastResultAndReportsIt() async throws {
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let (searching, started) = AsyncStream.makeStream(of: Void.self)
        let engine = TwoTierEngine(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false), beforeFinal: {
            started.yield()
            try? await Task.sleep(for: .seconds(60))
        })

        let outcome = try await cancelARun(on: RunGate(), pasteboard: pasteboard, engine: engine, cancelWhen: searching)

        #expect(outcome == .replaced(before: 100, after: 60))
        #expect(await pasteboard.writes == [pngBytes(60)])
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
