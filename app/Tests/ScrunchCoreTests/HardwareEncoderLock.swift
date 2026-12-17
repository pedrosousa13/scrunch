import Foundation
import Synchronization
import Testing

/// The Mac's hardware HEVC encoder, which ImageIO's HEIC encode and AVFoundation's video encodes
/// share (#306). When a video test encodes while a HEIC is encoded, the HEIC encode can fail
/// ("Unsupported profile HEVC_Main444_AutoLevel") and return no image, and a video can lose its
/// HEVC codec. So every test that encodes a HEIC or a video takes this one lock, through the
/// `.hardwareEncoder` trait, and no two of them run at once. Other tests still run in parallel.
enum HardwareEncoderLock {
    /// Whether this task already holds the lock: a fixture built in a test that holds it takes
    /// it again without waiting.
    @TaskLocal private static var isHeld = false
    private static let lock = AsyncLock()

    /// Runs `body` while no other test uses the encoder.
    static func exclusively<T>(_ body: () async throws -> T) async rethrows -> T {
        if isHeld { return try await body() }
        await lock.acquire()
        defer { lock.release() }
        return try await $isHeld.withValue(true) { try await body() }
    }

    /// A fixture made on first use, got under the lock: its first get encodes it (#306). The
    /// argument is an autoclosure, so that encode runs under the lock, not before it.
    static func get(_ made: @autoclosure () -> Result<Data, FixtureError>) async throws -> Data {
        try await exclusively { try made().get() }
    }
}

/// A lock that waits without blocking a thread, and hands itself on in the order asked.
private final class AsyncLock: Sendable {
    private let state = Mutex((held: false, waiters: [CheckedContinuation<Void, Never>]()))

    func acquire() async {
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let free = state.withLock { state in
                if state.held {
                    state.waiters.append(waiter)
                    return false
                }
                state.held = true
                return true
            }
            if free { waiter.resume() }
        }
    }

    func release() {
        let next = state.withLock { state -> CheckedContinuation<Void, Never>? in
            if state.waiters.isEmpty {
                state.held = false
                return nil
            }
            return state.waiters.removeFirst()
        }
        next?.resume()
    }
}

/// Runs each test of a suite, or one test, under `HardwareEncoderLock` (#306). Opt in with
/// `@Suite(.hardwareEncoder)` or `@Test(.hardwareEncoder)` on every test that encodes a HEIC or
/// a video.
struct HardwareEncoderTrait: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        try await HardwareEncoderLock.exclusively(function)
    }
}

extension Trait where Self == HardwareEncoderTrait {
    /// The test encodes a HEIC or a video with the shared hardware encoder (#306).
    static var hardwareEncoder: Self { HardwareEncoderTrait() }
}
