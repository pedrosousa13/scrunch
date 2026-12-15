import Foundation
import ScrunchCore
import Testing

/// #124: a new file of a watched folder is complete once its size and modification date have
/// stayed the same for its settle time, 1 s by default, and it has bytes. A screen recording
/// still being written keeps growing, so it is not. Sizes and a `TestClock` only; no file
/// system and no real time.
@Suite struct SettlingFileTests {
    private let clock = TestClock()

    @Test func aGrowingFileIsNotCompleteUntilItsSizeStopsChanging() {
        var file = SettlingFile(size: 1_000, modified: Date(timeIntervalSince1970: 0), at: clock.now)

        // A recording grows every 800 ms, for 4 s: never complete while it grows.
        for second in 1...5 {
            clock.advance(by: .milliseconds(800))
            let isComplete = file.isComplete(size: Int64(1_000 * (second + 1)), modified: Date(timeIntervalSince1970: Double(second)), at: clock.now)
            #expect(!isComplete)
        }
        #expect(file.next == clock.now.advanced(by: .seconds(1)))

        clock.advance(by: .milliseconds(999))
        let completeTooSoon = file.isComplete(size: 6_000, modified: Date(timeIntervalSince1970: 5), at: clock.now)
        #expect(!completeTooSoon)
        clock.advance(by: .milliseconds(1))
        let isComplete = file.isComplete(size: 6_000, modified: Date(timeIntervalSince1970: 5), at: clock.now)
        #expect(isComplete)
    }

    @Test func aFileThatDoesNotChangeIsCompleteAfterOneSecond() {
        var file = SettlingFile(size: 6_000, modified: Date(timeIntervalSince1970: 5), at: clock.now)

        #expect(file.next == clock.now.advanced(by: .seconds(1)))
        clock.advance(by: .seconds(1))
        let isComplete = file.isComplete(size: 6_000, modified: Date(timeIntervalSince1970: 5), at: clock.now)
        #expect(isComplete)
    }

    /// An empty file is still being written: it is complete only once it has bytes, and they
    /// stay the same for 1 s. Left empty, it is looked at every second for a minute, then only
    /// every minute.
    @Test func anEmptyFileIsNotCompleteAndIsGivenUpAfterAMinute() {
        var file = SettlingFile(size: 0, modified: Date(timeIntervalSince1970: 0), at: clock.now)
        let start = clock.now

        while file.next <= start.advanced(by: .seconds(60)) {
            clock.advance(by: clock.now.duration(to: file.next))
            let isComplete = file.isComplete(size: 0, modified: Date(timeIntervalSince1970: 0), at: clock.now)
            #expect(!isComplete)
        }
        #expect(file.next == clock.now.advanced(by: .seconds(60)))
    }
}
