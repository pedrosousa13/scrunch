import Foundation
import Synchronization
import Testing

/// The shared hardware HEVC encoder's lock (#306): work under it never overlaps.
@Suite struct HardwareEncoderLockTests {
    /// How many bodies run at once now, and the most that ever did.
    final class Overlap: Sendable {
        private let counts = Mutex((now: 0, most: 0))
        var most: Int { counts.withLock { $0.most } }
        func enter() { counts.withLock { $0.now += 1; $0.most = max($0.most, $0.now) } }
        func leave() { counts.withLock { $0.now -= 1 } }
    }

    @Test func bodiesUnderTheLockNeverOverlap() async {
        let overlap = Overlap()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    await HardwareEncoderLock.exclusively {
                        overlap.enter()
                        for _ in 0..<50 { await Task.yield() }
                        overlap.leave()
                    }
                }
            }
        }
        #expect(overlap.most == 1)
    }

    /// A fixture built in a test that already holds the lock takes it again without waiting.
    @Test func theLockCanBeTakenAgainInsideIt() async {
        let inner = await HardwareEncoderLock.exclusively { await HardwareEncoderLock.exclusively { 7 } }
        #expect(inner == 7)
    }

    /// A fixture that cannot be made fails the test that uses it, with the fixture's name.
    @Test func aFixtureThatCannotBeMadeNamesItself() {
        let made = Fixture.make("brokenHEIC") { throw FixtureError("CGImageDestinationFinalize") }
        #expect {
            try made.get()
        } throws: { error in
            "\(error)".contains("brokenHEIC") && "\(error)".contains("CGImageDestinationFinalize")
        }
    }
}
