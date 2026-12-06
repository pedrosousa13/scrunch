import Foundation
import ScrunchCore
import ScrunchDecoderProtocol
import ScrunchDecoderService
import ScrunchEngine
import Synchronization
import Testing

/// The "Own PNG quantizer" flag (#184) on its way from the app to the engine: every request that
/// can quantize a PNG carries it. The first tier is lossless and quantizes nothing, so it has no
/// such flag.
@Suite struct OwnPNGQuantizerProtocolTests {
    /// The flag reaches the engine's options as the app sent it, on or off.
    @Test(arguments: [true, false])
    func theFlagReachesTheEngine(ownPNGQuantizer: Bool) async throws {
        let seen = Mutex<[Bool]>([])
        let service = DecoderService(search: { input, options, _ in
            seen.withLock { $0.append(options.ownPngQuantizer) }
            return HDRShrinkProtocolTests.result(input, reason: .alreadyOptimal, changed: false)
        })

        _ = try await InProcessHelper(service).engine().optimize(
            Fixture.compressible, quality: .balanced, metadata: ScrunchCore.MetadataPolicy(), budget: nil, shrinkHDR: true,
            pureRustPNG: false, ownPNGQuantizer: ownPNGQuantizer
        )

        #expect(seen.withLock { $0 } == [ownPNGQuantizer])
    }

    /// A conversion sends the flag to the helper too.
    @Test(arguments: [true, false])
    func aConversionSendsTheFlag(ownPNGQuantizer: Bool) async throws {
        let helper = RecordsOwnPNGQuantizer()
        let engine = InProcessHelper(helper).engine()

        _ = try await engine.convert(
            Fixture.photoJPEG, to: .png, quality: .balanced, metadata: ScrunchCore.MetadataPolicy(), pureRustPNG: false,
            ownPNGQuantizer: ownPNGQuantizer, pureRustWebP: false
        )

        #expect(helper.seen == [ownPNGQuantizer])
    }

    /// The helper converts a JPEG to PNG with the flag on, and the result is a PNG.
    @Test func theHelperConvertsToPNGWithTheOwnQuantizer() async throws {
        let png = try await InProcessHelper(DecoderService()).engine().convert(
            Fixture.photoJPEG, to: .png, quality: .balanced, metadata: ScrunchCore.MetadataPolicy(), pureRustPNG: false,
            ownPNGQuantizer: true, pureRustWebP: false
        )

        #expect(png.starts(with: [0x89, 0x50, 0x4E, 0x47]))
    }
}

/// A helper that records the "Own PNG quantizer" flag of each request.
private final class RecordsOwnPNGQuantizer: NSObject, DecoderXPC, @unchecked Sendable {
    private let lock = NSLock()
    private var flags: [Bool] = []
    var seen: [Bool] { lock.withLock { flags } }

    private func record(_ flag: Bool) { lock.withLock { flags.append(flag) } }

    func optimize(
        _ image: Data, id: UUID, quality: String, budgetMilliseconds: Int, removeLocation: Bool, keepOtherMetadata: Bool,
        shrinkHDR: Bool, pureRustPNG: Bool, ownPNGQuantizer: Bool,
        reply: @escaping @Sendable (Data?, Bool, String?, String?) -> Void
    ) {
        record(ownPNGQuantizer)
        reply(nil, false, ScrunchDecoderProtocol.UnchangedReason.alreadyOptimal.rawValue, nil)
    }
    func cancelOptimize(id: UUID, reply: @escaping @Sendable () -> Void) { reply() }
    func optimizeFast(
        _ image: Data, removeLocation: Bool, keepOtherMetadata: Bool, pureRustPNG: Bool,
        reply: @escaping @Sendable (Data?, Bool, String?, String?) -> Void
    ) {
        reply(nil, false, ScrunchDecoderProtocol.UnchangedReason.alreadyOptimal.rawValue, nil)
    }
    func convert(
        _ image: Data, format: String, quality: String, removeLocation: Bool, keepOtherMetadata: Bool, pureRustPNG: Bool,
        ownPNGQuantizer: Bool, pureRustWebP: Bool,
        reply: @escaping @Sendable (Data?, String?) -> Void
    ) {
        record(ownPNGQuantizer)
        reply(Data([0x89, 0x50, 0x4E, 0x47]), nil)
    }
    func exitIfIdle() {}
    func decode(_ image: Data, reply: @escaping @Sendable (Data?, Int, Int, String?) -> Void) { reply(nil, 0, 0, "unused") }

    #if DEBUG
    func crashForTesting(reply: @escaping @Sendable () -> Void) {}
    func stallForTesting(seconds: Double, reply: @escaping @Sendable () -> Void) {}
    func processIDForTesting(reply: @escaping @Sendable (Int32) -> Void) {}
    func stallsInProgressForTesting(reply: @escaping @Sendable (Int) -> Void) {}
    func compressionsRunningForTesting(reply: @escaping @Sendable (Int) -> Void) {}
    #endif
}
