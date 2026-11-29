import Foundation
import ScrunchCore
import ScrunchDecoderProtocol
import ScrunchDecoderService
import Testing

/// Serves an exported object on an in-process anonymous listener, standing in for the helper.
final class InProcessHelper: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let listener = NSXPCListener.anonymous()
    private let exported: NSObject

    init(_ exported: NSObject = DecoderService()) {
        self.exported = exported
        super.init()
        listener.delegate = self
        listener.resume()
    }

    /// An in-process helper never exits, so by default do not wait for it after a timeout.
    func engine(timeout: Duration = XPCEngine.defaultTimeout, helperWatchdog: Duration = .zero) -> XPCEngine {
        // The engine keeps the helper alive: the listener holds its delegate weakly.
        XPCEngine(timeout: timeout, helperWatchdog: helperWatchdog) {
            NSXPCConnection(listenerEndpoint: self.listener.endpoint)
        }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        DecoderService.configure(connection, exporting: exported)
        return true
    }
}

@Suite struct XPCEngineTests {
    @Test func decodesAPNGToRGBAPixels() async throws {
        let image = try await InProcessHelper().engine().decode(Fixture.compressible)

        #expect(image.width == 64)
        #expect(image.height == 64)
        #expect(image.rgba.count == 64 * 64 * 4)
    }

    @Test func convertsAJPEGToAPNGWithTheSamePixels() async throws {
        let engine = InProcessHelper().engine()

        let png = try await engine.convert(Fixture.photoJPEG, to: .png, quality: .lossless)

        #expect(png.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        #expect(try await engine.decode(png) == engine.decode(Fixture.photoJPEG))
    }

    @Test func reportsWhetherAnImageIsOpaque() async throws {
        let engine = InProcessHelper().engine()

        #expect(try await engine.isOpaque(Fixture.compressible))
        #expect(try await engine.isOpaque(Fixture.photoJPEG))
        await #expect(throws: EngineFailure.self) { try await engine.isOpaque(Data("x".utf8)) }
    }

    @Test func aConversionTheEngineRefusesFails() async {
        await #expect(throws: EngineFailure.self) {
            try await InProcessHelper().engine().convert(Data("not an image".utf8), to: .jpeg, quality: .balanced)
        }
    }
}

/// Never answers its first request, or answers it only after `answerAfter`; answers later ones
/// like the real helper.
final class StallsOnce: NSObject, DecoderXPC, @unchecked Sendable {
    private let lock = NSLock()
    private var stalled: [Any] = []
    private let real = DecoderService()
    private let answerAfter: Duration?

    init(answerAfter: Duration? = nil) {
        self.answerAfter = answerAfter
    }

    /// Runs `answer` now, unless this is the first request.
    private func answer(_ reply: Any, _ answer: @escaping @Sendable () -> Void) {
        let first = lock.withLock {
            guard stalled.isEmpty else { return false }
            stalled.append(reply)  // Kept, so XPC does not complain that the reply was dropped.
            return true
        }
        guard first else { return answer() }
        if let answerAfter {
            let (seconds, attoseconds) = answerAfter.components
            let delay = Double(seconds) + Double(attoseconds) / 1e18
            DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: answer)
        }
    }

    func optimize(_ image: Data, quality: String, budgetMilliseconds: Int, reply: @escaping @Sendable (Data?, String?, String?) -> Void) {
        answer(reply) { self.real.optimize(image, quality: quality, budgetMilliseconds: budgetMilliseconds, reply: reply) }
    }

    func cancelOptimize(reply: @escaping @Sendable () -> Void) {
        real.cancelOptimize(reply: reply)
    }

    func optimizeFast(_ image: Data, reply: @escaping @Sendable (Data?, String?, String?) -> Void) {
        answer(reply) { self.real.optimizeFast(image, reply: reply) }
    }

    func convert(_ image: Data, format: String, quality: String, reply: @escaping @Sendable (Data?, String?) -> Void) {
        answer(reply) { self.real.convert(image, format: format, quality: quality, reply: reply) }
    }

    func isOpaque(_ image: Data, reply: @escaping @Sendable (Bool, String?) -> Void) {
        answer(reply) { self.real.isOpaque(image, reply: reply) }
    }

    func decode(_ image: Data, reply: @escaping @Sendable (Data?, Int, Int, String?) -> Void) {
        answer(reply) { self.real.decode(image, reply: reply) }
    }

    #if DEBUG
    func crashForTesting(reply: @escaping @Sendable () -> Void) {}
    func stallForTesting(seconds: Double, reply: @escaping @Sendable () -> Void) {}
    func processIDForTesting(reply: @escaping @Sendable (Int32) -> Void) {}
    func stallsInProgressForTesting(reply: @escaping @Sendable (Int) -> Void) {}
    #endif
}

extension XPCEngineTests {
    @Test func aRequestTheHelperDoesNotAnswerTimesOutAndTheNextOneWorks() async throws {
        let engine = InProcessHelper(StallsOnce()).engine(timeout: .milliseconds(200))

        let start = ContinuousClock.now
        await #expect(throws: EngineFailure.timedOut) { try await engine.decode(Fixture.minimal) }
        #expect(ContinuousClock.now - start < .seconds(2))

        let image = try await engine.decode(Fixture.minimal)
        #expect(image.width == 1)
    }

    @Test func invalidInputIsRejectedWithAReadableReason() async {
        let engine = InProcessHelper().engine()

        await #expect(throws: EngineFailure.rejected("not an image format Scrunch decodes")) {
            try await engine.decode(Data("not an image".utf8))
        }
        await #expect(throws: EngineFailure.self) { try await engine.optimize(Data("x".utf8), quality: .balanced) }
    }

    @Test func optimizeReturnsTheSmallerImageOrNilWhenItDoesNotShrink() async throws {
        let engine = InProcessHelper().engine()

        guard case let .smaller(smaller) = try await engine.optimize(Fixture.compressible, quality: .lossless) else {
            Issue.record("expected a smaller PNG")
            return
        }
        #expect(smaller.count < Fixture.compressible.count)
        #expect(try await engine.optimize(Fixture.minimal, quality: .balanced) == .unchanged(.alreadyOptimal))
    }

    @Test func theBudgetReachesTheEngine() async throws {
        let engine = InProcessHelper().engine()

        let outcome = try await engine.optimize(Fixture.compressible, quality: .lossless, budget: .zero)

        #expect(outcome == .unchanged(.outOfTime))
    }

    @Test func theFastTierShrinksAPNGLosslesslyAndLeavesAJPEG() async throws {
        let engine = InProcessHelper().engine()

        guard case let .smaller(smaller) = try await engine.optimizeFast(Fixture.compressible) else {
            Issue.record("expected a smaller PNG")
            return
        }
        #expect(try await engine.decode(smaller) == engine.decode(Fixture.compressible))
        #expect(try await engine.optimizeFast(Fixture.photoJPEG) == .unchanged(.alreadyOptimal))
    }

    @Test func theQualityPresetReachesTheEngine() async throws {
        let engine = InProcessHelper().engine()

        let lossless = try await engine.optimize(Fixture.photoJPEG, quality: .lossless)
        guard case let .smaller(smallest) = try await engine.optimize(Fixture.photoJPEG, quality: .smallest) else {
            Issue.record("expected a smaller JPEG")
            return
        }

        #expect(lossless == .unchanged(.alreadyOptimal))  // JPEG has no lossless path yet (#30).
        #expect(smallest.count < Fixture.photoJPEG.count)
        #expect(smallest.starts(with: [0xFF, 0xD8, 0xFF]))
    }
}

extension XPCEngineTests {
    @Test func aCancelledRequestReturnsAtOnce() async {
        let engine = InProcessHelper(StallsOnce()).engine(timeout: .seconds(30))

        let start = ContinuousClock.now
        let task = Task { try await engine.optimize(Fixture.compressible, quality: .balanced) }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()

        await #expect(throws: EngineFailure.cancelled) { try await task.value }
        #expect(ContinuousClock.now - start < .seconds(2))
    }

    @Test func aRequestWaitingForAStuckHelperReturnsAtOnceWhenCancelled() async {
        // The helper never exits, so the next request would wait the whole watchdog.
        let engine = InProcessHelper(StallsOnce()).engine(timeout: .milliseconds(200), helperWatchdog: .seconds(30))
        await #expect(throws: EngineFailure.timedOut) { try await engine.decode(Fixture.minimal) }

        let start = ContinuousClock.now
        let task = Task { try await engine.decode(Fixture.minimal) }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()

        await #expect(throws: EngineFailure.cancelled) { try await task.value }
        #expect(ContinuousClock.now - start < .seconds(2))
    }

    @Test func aCancelledRequestThatTheHelperFinishesDoesNotHoldUpTheNext() async throws {
        // The helper never exits, so waiting for it would take the whole watchdog.
        let engine = InProcessHelper(StallsOnce(answerAfter: .milliseconds(300))).engine(helperWatchdog: .seconds(30))
        let task = Task { try await engine.decode(Fixture.minimal) }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await #expect(throws: EngineFailure.cancelled) { try await task.value }

        let start = ContinuousClock.now
        let image = try await engine.decode(Fixture.minimal)
        #expect(image.width == 1)
        #expect(ContinuousClock.now - start < .seconds(2))
    }
}

extension XPCEngineTests {
    @Test func cancellingASearchEndsItInTheHelperSoTheNextRequestStartsAtOnce() async throws {
        // The helper never exits, so without ending the search the next request waits until
        // the search has used its budget.
        let engine = InProcessHelper().engine(helperWatchdog: .seconds(30))
        let image = Fixture.screenshot
        let task = Task { try await engine.optimize(image, quality: .smallest) }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        await #expect(throws: EngineFailure.cancelled) { try await task.value }

        let start = ContinuousClock.now
        _ = try await engine.optimizeFast(Fixture.compressible)
        #expect(ContinuousClock.now - start < .milliseconds(400))
    }
}

/// Stands in for the helper process, which serves every connection: a conversion stalls for
/// `stall`, anything else answers at once. Records each request that reaches it on another
/// connection while a stalled conversion is still running, which in the real helper would queue
/// behind that work or die by its watchdog.
final class BusyHelper: NSObject, DecoderXPC, @unchecked Sendable {
    private let lock = NSLock()
    private let stall: Duration
    private var stalling: [ObjectIdentifier: Int] = [:]
    private var collided = 0
    var collisions: Int { lock.withLock { collided } }

    init(stall: Duration) {
        self.stall = stall
    }

    private func arrive() -> ObjectIdentifier {
        let connection = ObjectIdentifier(NSXPCConnection.current()!)
        lock.withLock {
            if stalling.contains(where: { $0.key != connection && $0.value > 0 }) { collided += 1 }
        }
        return connection
    }

    func convert(_ image: Data, format: String, quality: String, reply: @escaping @Sendable (Data?, String?) -> Void) {
        let connection = arrive()
        lock.withLock { stalling[connection, default: 0] += 1 }
        let (seconds, attoseconds) = stall.components
        DispatchQueue.global().asyncAfter(deadline: .now() + Double(seconds) + Double(attoseconds) / 1e18) {
            self.lock.withLock { self.stalling[connection, default: 1] -= 1 }
            reply(image, nil)
        }
    }

    func optimize(_ image: Data, quality: String, budgetMilliseconds: Int, reply: @escaping @Sendable (Data?, String?, String?) -> Void) {
        _ = arrive()
        reply(nil, UnchangedReason.alreadyOptimal.rawValue, nil)
    }

    func cancelOptimize(reply: @escaping @Sendable () -> Void) {
        reply()
    }

    func optimizeFast(_ image: Data, reply: @escaping @Sendable (Data?, String?, String?) -> Void) {
        _ = arrive()
        reply(nil, UnchangedReason.alreadyOptimal.rawValue, nil)
    }

    func isOpaque(_ image: Data, reply: @escaping @Sendable (Bool, String?) -> Void) {
        _ = arrive()
        reply(true, nil)
    }

    func decode(_ image: Data, reply: @escaping @Sendable (Data?, Int, Int, String?) -> Void) {
        _ = arrive()
        reply(nil, 0, 0, "unused")
    }

    #if DEBUG
    func crashForTesting(reply: @escaping @Sendable () -> Void) {}
    func stallForTesting(seconds: Double, reply: @escaping @Sendable () -> Void) {}
    func processIDForTesting(reply: @escaping @Sendable (Int32) -> Void) {}
    func stallsInProgressForTesting(reply: @escaping @Sendable (Int) -> Void) {}
    #endif
}

extension XPCEngineTests {
    /// Conversions and optimizations run at once in the app (#7). Conversions here outlast the
    /// timeout, so their connections keep being retired while other requests start. With many
    /// requests waiting for the same stuck helper, some resume only after the first to resume has
    /// opened a new connection and got stuck again; they must wait again, not open another.
    @Test func noRequestReachesTheHelperWhileARetiredRequestStillRunsThere() async {
        let helper = BusyHelper(stall: .milliseconds(20))
        let engine = InProcessHelper(helper).engine(timeout: .milliseconds(1), helperWatchdog: .seconds(30))

        await withTaskGroup(of: Void.self) { group in
            for worker in 0..<400 {
                group.addTask {
                    for round in 0..<4 {
                        if (worker + round) % 3 == 0 {
                            _ = try? await engine.convert(Fixture.minimal, to: .png, quality: .balanced)
                        } else {
                            _ = try? await engine.optimize(Fixture.minimal, quality: .balanced)
                        }
                    }
                }
            }
        }

        #expect(helper.collisions == 0)
    }
}
