import Foundation
import ScrunchCore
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
        let service = DecoderService(watchdog: InProcessHelper.hangGuard, search: { input, options, _ in
            seen.withLock { $0.append(options.ownPngQuantizer) }
            return HDRShrinkProtocolTests.result(input, reason: .alreadyOptimal, changed: false)
        })

        _ = try await InProcessHelper(service).engine().optimize(
            Fixture.compressible, quality: .balanced, metadata: ScrunchCore.MetadataPolicy(), budget: nil, shrinkHDR: true,
            pureRustPNG: false, ownPNGQuantizer: ownPNGQuantizer, pureRustJPEG: false
        )

        #expect(seen.withLock { $0 } == [ownPNGQuantizer])
    }

    /// A conversion sends the flag to the helper too.
    @Test(arguments: [true, false])
    func aConversionSendsTheFlag(ownPNGQuantizer: Bool) async throws {
        let helper = RecordsEncoderFlags()
        let engine = InProcessHelper(helper).engine()

        _ = try await engine.convert(
            Fixture.photoJPEG, to: .png, quality: .balanced, metadata: ScrunchCore.MetadataPolicy(), pureRustPNG: false,
            ownPNGQuantizer: ownPNGQuantizer, pureRustWebP: false, pureRustJPEG: false
        )

        #expect(helper.ownPNGQuantizer == [ownPNGQuantizer])
    }

    /// The helper converts a JPEG to PNG with the flag on, and the result is a PNG. The request
    /// timeout and the helper's watchdog are only hang guards here, far past any real conversion,
    /// so the test does not depend on the machine's speed and stays in the main run.
    @Test func theHelperConvertsToPNGWithTheOwnQuantizer() async throws {
        let helper = InProcessHelper(DecoderService(watchdog: InProcessHelper.hangGuard))
        let png = try await helper.engine(timeout: InProcessHelper.hangGuard).convert(
            Fixture.photoJPEG, to: .png, quality: .balanced, metadata: ScrunchCore.MetadataPolicy(), pureRustPNG: false,
            ownPNGQuantizer: true, pureRustWebP: false, pureRustJPEG: false
        )

        #expect(png.starts(with: [0x89, 0x50, 0x4E, 0x47]))
    }
}
