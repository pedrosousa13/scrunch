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

    func engine(timeout: Duration = XPCEngine.defaultTimeout) -> XPCEngine {
        // The engine keeps the helper alive: the listener holds its delegate weakly.
        // An in-process helper never exits, so do not wait long for it after a timeout.
        XPCEngine(timeout: timeout, helperWatchdog: .zero) {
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

/// Never answers its first request; answers later ones like the real helper.
final class StallsOnce: NSObject, DecoderXPC, @unchecked Sendable {
    private let lock = NSLock()
    private var stalled: [Any] = []
    private let real = DecoderService()

    private func stallFirst(_ reply: Any) -> Bool {
        lock.withLock {
            guard stalled.isEmpty else { return false }
            stalled.append(reply)  // Kept, so XPC does not complain that the reply was dropped.
            return true
        }
    }

    func optimize(_ image: Data, quality: String, reply: @escaping @Sendable (Data?, String?, String?) -> Void) {
        if !stallFirst(reply) { real.optimize(image, quality: quality, reply: reply) }
    }

    func convert(_ image: Data, format: String, quality: String, reply: @escaping @Sendable (Data?, String?) -> Void) {
        if !stallFirst(reply) { real.convert(image, format: format, quality: quality, reply: reply) }
    }

    func isOpaque(_ image: Data, reply: @escaping @Sendable (Bool, String?) -> Void) {
        if !stallFirst(reply) { real.isOpaque(image, reply: reply) }
    }

    func decode(_ image: Data, reply: @escaping @Sendable (Data?, Int, Int, String?) -> Void) {
        if !stallFirst(reply) { real.decode(image, reply: reply) }
    }

    #if DEBUG
    func crashForTesting(reply: @escaping @Sendable () -> Void) {}
    func stallForTesting(seconds: Double, reply: @escaping @Sendable () -> Void) {}
    func processIDForTesting(reply: @escaping @Sendable (Int32) -> Void) {}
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
}
