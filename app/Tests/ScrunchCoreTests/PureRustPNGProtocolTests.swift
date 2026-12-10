import Foundation
import ScrunchCore
import ScrunchDecoderProtocol
import ScrunchDecoderService
import ScrunchEngine
import Synchronization
import Testing

/// The "Pure-Rust PNG compression" flag (#183) on its way from the app to the engine: every
/// request that can compress a PNG carries it, so no PNG is deflated by the other back end.
@Suite struct PureRustPNGProtocolTests {
    /// The flag reaches the engine's options as the app sent it, on or off.
    @Test(arguments: [true, false])
    func theFlagReachesTheEngine(pureRustPNG: Bool) async throws {
        let seen = Mutex<[Bool]>([])
        let service = DecoderService(watchdog: InProcessHelper.hangGuard, search: { input, options, _ in
            seen.withLock { $0.append(options.pureRustPng) }
            return HDRShrinkProtocolTests.result(input, reason: .alreadyOptimal, changed: false)
        })

        _ = try await InProcessHelper(service).engine().optimize(
            Fixture.compressible, quality: .balanced, metadata: ScrunchCore.MetadataPolicy(), budget: nil, shrinkHDR: true,
            pureRustPNG: pureRustPNG, ownPNGQuantizer: false, pureRustJPEG: false
        )

        #expect(seen.withLock { $0 } == [pureRustPNG])
    }

    /// The first tier and a conversion send the flag to the helper too.
    @Test(arguments: [true, false])
    func theFirstTierAndAConversionSendTheFlag(pureRustPNG: Bool) async throws {
        let helper = RecordsEncoderFlags()
        let engine = InProcessHelper(helper).engine()

        _ = try await engine.optimizeFast(Fixture.compressible, metadata: ScrunchCore.MetadataPolicy(), pureRustPNG: pureRustPNG)
        _ = try await engine.convert(
            Fixture.photoJPEG, to: .png, quality: .balanced, metadata: ScrunchCore.MetadataPolicy(), pureRustPNG: pureRustPNG,
            ownPNGQuantizer: false, pureRustWebP: false, pureRustJPEG: false
        )

        #expect(helper.pureRustPNG == [pureRustPNG, pureRustPNG])
    }
}

/// A helper that records the "Pure-Rust PNG compression" (#183), "Own PNG quantizer" (#184) and
/// "Pure-Rust JPEG encoder" (#186) flags of each request that has them.
final class RecordsEncoderFlags: NSObject, DecoderXPC, @unchecked Sendable {
    private let lock = NSLock()
    private var pureRustPNGFlags: [Bool] = []
    private var ownPNGQuantizerFlags: [Bool] = []
    private var pureRustJPEGFlags: [Bool] = []
    var pureRustPNG: [Bool] { lock.withLock { pureRustPNGFlags } }
    var ownPNGQuantizer: [Bool] { lock.withLock { ownPNGQuantizerFlags } }
    var pureRustJPEG: [Bool] { lock.withLock { pureRustJPEGFlags } }

    private func record(pureRustPNG: Bool, ownPNGQuantizer: Bool? = nil, pureRustJPEG: Bool? = nil) {
        lock.withLock {
            pureRustPNGFlags.append(pureRustPNG)
            if let ownPNGQuantizer { ownPNGQuantizerFlags.append(ownPNGQuantizer) }
            if let pureRustJPEG { pureRustJPEGFlags.append(pureRustJPEG) }
        }
    }

    func optimize(
        _ image: Data, id: UUID, quality: String, budgetMilliseconds: Int, removeLocation: Bool, keepOtherMetadata: Bool,
        shrinkHDR: Bool, pureRustPNG: Bool, ownPNGQuantizer: Bool, pureRustJPEG: Bool,
        reply: @escaping @Sendable (Data?, Bool, NSNumber?, String?, String?) -> Void
    ) {
        record(pureRustPNG: pureRustPNG, ownPNGQuantizer: ownPNGQuantizer, pureRustJPEG: pureRustJPEG)
        reply(nil, false, nil, ScrunchDecoderProtocol.UnchangedReason.alreadyOptimal.rawValue, nil)
    }
    /// Fit under (#121) is not part of what this fake helper tests.
    func fitUnder(
        _ image: Data, id: UUID, maxBytes: Int, quality: String, removeLocation: Bool, keepOtherMetadata: Bool,
        pureRustPNG: Bool, ownPNGQuantizer: Bool, pureRustJPEG: Bool,
        reply: @escaping @Sendable (Data?, Bool, String?, String?) -> Void
    ) {
        reply(nil, false, nil, "not in this fake")
    }

    func cancelOptimize(id: UUID, reply: @escaping @Sendable () -> Void) { reply() }
    func optimizeFast(
        _ image: Data, removeLocation: Bool, keepOtherMetadata: Bool, pureRustPNG: Bool,
        reply: @escaping @Sendable (Data?, Bool, NSNumber?, String?, String?) -> Void
    ) {
        record(pureRustPNG: pureRustPNG)
        reply(nil, false, nil, ScrunchDecoderProtocol.UnchangedReason.alreadyOptimal.rawValue, nil)
    }
    func convert(
        _ image: Data, format: String, quality: String, budgetMilliseconds: Int, removeLocation: Bool, keepOtherMetadata: Bool, pureRustPNG: Bool,
        ownPNGQuantizer: Bool, pureRustWebP: Bool, pureRustJPEG: Bool,
        reply: @escaping @Sendable (Data?, String?, String?) -> Void
    ) {
        record(pureRustPNG: pureRustPNG, ownPNGQuantizer: ownPNGQuantizer, pureRustJPEG: pureRustJPEG)
        reply(Data([0x89, 0x50, 0x4E, 0x47]), nil, nil)
    }
    func exitIfIdle() {}
    func downscale(
        _ image: Data, cropX: Int, cropY: Int, cropWidth: Int, cropHeight: Int, percent: Int, longestSide: Int,
        quality: String, removeLocation: Bool, keepOtherMetadata: Bool, pureRustPNG: Bool, ownPNGQuantizer: Bool,
        pureRustJPEG: Bool, reply: @escaping @Sendable (Data?, Int, Int, Bool, String?) -> Void
    ) {
        reply(nil, 0, 0, false, "unused")
    }

    func shownSize(_ image: Data, reply: @escaping @Sendable (Int, Int, String?) -> Void) { reply(0, 0, "unused") }

    func shrinkVideo(_ request: VideoRequest, reply: @escaping @Sendable (VideoReply?, String?) -> Void) { reply(nil, "unused") }

    func decode(_ image: Data, reply: @escaping @Sendable (Data?, Int, Int, String?) -> Void) { reply(nil, 0, 0, "unused") }

    #if DEBUG
    func crashForTesting(reply: @escaping @Sendable () -> Void) {}
    func stallForTesting(seconds: Double, reply: @escaping @Sendable () -> Void) {}
    func processIDForTesting(reply: @escaping @Sendable (Int32) -> Void) {}
    func stallsInProgressForTesting(reply: @escaping @Sendable (Int) -> Void) {}
    func compressionsRunningForTesting(reply: @escaping @Sendable (Int) -> Void) {}
    #endif
}
