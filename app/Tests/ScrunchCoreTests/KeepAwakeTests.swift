import Foundation
import ScrunchCore
import Testing

/// Records each begin and end of the system activity, in order.
final class FakeSystemActivity: SystemActivity, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    var events: [String] { lock.withLock { recorded } }

    func begin(reason: String) { lock.withLock { recorded.append("begin: \(reason)") } }
    func end() { lock.withLock { recorded.append("end") } }
}

/// Keeps the Mac from idle sleep while a video job runs (#132).
@Suite struct KeepAwakeTests {
    private struct Failure: Error {}

    @Test func theFirstJobBeginsTheActivityAndItsEndEndsIt() async {
        let activity = FakeSystemActivity()
        let keepAwake = KeepAwake(activity: activity)

        let seen = await keepAwake.run { activity.events }

        #expect(seen == ["begin: Shrinking a video"])
        #expect(activity.events == ["begin: Shrinking a video", "end"])
    }

    @Test func twoJobsAtOnceHoldOneActivityUntilTheLastEnds() async throws {
        let activity = FakeSystemActivity()
        let keepAwake = KeepAwake(activity: activity)
        let (firstStarted, startFirst) = AsyncStream.makeStream(of: Void.self)
        let (firstReleased, releaseFirst) = AsyncStream.makeStream(of: Void.self)
        let (secondReleased, releaseSecond) = AsyncStream.makeStream(of: Void.self)

        let first = Task {
            await keepAwake.run {
                startFirst.yield()
                for await _ in firstReleased { break }
            }
        }
        for await _ in firstStarted { break }
        let (secondStarted, startSecond) = AsyncStream.makeStream(of: Void.self)
        let second = Task {
            await keepAwake.run {
                startSecond.yield()
                for await _ in secondReleased { break }
            }
        }
        for await _ in secondStarted { break }
        #expect(activity.events == ["begin: Shrinking a video"])

        releaseFirst.yield()
        await first.value
        #expect(activity.events == ["begin: Shrinking a video"])

        releaseSecond.yield()
        await second.value
        #expect(activity.events == ["begin: Shrinking a video", "end"])
    }

    @Test func aJobThatFailsEndsTheActivity() async {
        let activity = FakeSystemActivity()
        let keepAwake = KeepAwake(activity: activity)

        await #expect(throws: Failure.self) {
            try await keepAwake.run { throw Failure() }
        }

        #expect(activity.events == ["begin: Shrinking a video", "end"])
    }

    @Test func aCancelledJobEndsTheActivity() async {
        let activity = FakeSystemActivity()
        let keepAwake = KeepAwake(activity: activity)
        let (started, start) = AsyncStream.makeStream(of: Void.self)

        let job = Task {
            try await keepAwake.run {
                start.yield()
                try await Task.sleep(for: .seconds(3_600))
            }
        }
        for await _ in started { break }
        job.cancel()

        await #expect(throws: CancellationError.self) { try await job.value }
        #expect(activity.events == ["begin: Shrinking a video", "end"])
    }

    @Test func aJobAfterTheLastEndedBeginsTheActivityAgain() async {
        let activity = FakeSystemActivity()
        let keepAwake = KeepAwake(activity: activity)

        await keepAwake.run {}
        await keepAwake.run {}

        #expect(activity.events == ["begin: Shrinking a video", "end", "begin: Shrinking a video", "end"])
    }
}
