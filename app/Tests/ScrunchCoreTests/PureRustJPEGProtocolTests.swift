import Foundation
import ScrunchCore
import ScrunchDecoderService
import ScrunchEngine
import Synchronization
import Testing

/// The "Pure-Rust JPEG encoder" flag (#186) on its way from the app to the engine: every request
/// that can encode a JPEG carries it. The first tier never encodes, so it has no such flag.
@Suite struct PureRustJPEGProtocolTests {
    /// The flag reaches the engine's options for the final search as the app sent it, on or off.
    @Test(arguments: [true, false])
    func theFlagReachesTheEngine(pureRustJPEG: Bool) async throws {
        let seen = Mutex<[Bool]>([])
        let service = DecoderService(watchdog: InProcessHelper.hangGuard, search: { input, options, _ in
            seen.withLock { $0.append(options.pureRustJpeg) }
            return HDRShrinkProtocolTests.result(input, reason: .alreadyOptimal, changed: false)
        })

        _ = try await InProcessHelper(service).engine().optimize(
            Fixture.photoJPEG, quality: .balanced, metadata: ScrunchCore.MetadataPolicy(), budget: nil, shrinkHDR: true,
            pureRustPNG: false, ownPNGQuantizer: false, pureRustJPEG: pureRustJPEG
        )

        #expect(seen.withLock { $0 } == [pureRustJPEG])
    }

    /// The flag reaches the engine's options for a conversion as the app sent it, on or off.
    @Test(arguments: [true, false])
    func theFlagReachesTheEnginesConversion(pureRustJPEG: Bool) async throws {
        let seen = Mutex<[Bool]>([])
        let service = DecoderService(watchdog: InProcessHelper.hangGuard, conversion: { input, _, options in
            seen.withLock { $0.append(options.pureRustJpeg) }
            return input
        })

        _ = try await InProcessHelper(service).engine().convert(
            Fixture.compressible, to: .jpeg, quality: .balanced, metadata: ScrunchCore.MetadataPolicy(), pureRustPNG: false,
            ownPNGQuantizer: false, pureRustWebP: false, pureRustJPEG: pureRustJPEG
        )

        #expect(seen.withLock { $0 } == [pureRustJPEG])
    }

    /// The final search and a conversion send the flag to the helper.
    @Test(arguments: [true, false])
    func theFinalSearchAndAConversionSendTheFlag(pureRustJPEG: Bool) async throws {
        let helper = RecordsEncoderFlags()
        let engine = InProcessHelper(helper).engine()

        _ = try await engine.optimize(
            Fixture.photoJPEG, quality: .balanced, metadata: ScrunchCore.MetadataPolicy(), budget: nil, shrinkHDR: true,
            pureRustPNG: false, ownPNGQuantizer: false, pureRustJPEG: pureRustJPEG
        )
        _ = try await engine.convert(
            Fixture.compressible, to: .jpeg, quality: .balanced, metadata: ScrunchCore.MetadataPolicy(), pureRustPNG: false,
            ownPNGQuantizer: false, pureRustWebP: false, pureRustJPEG: pureRustJPEG
        )

        #expect(helper.pureRustJPEG == [pureRustJPEG, pureRustJPEG])
    }

    /// The helper converts a PNG to JPEG with the flag on, and the result is a JPEG. The request
    /// timeout and the helper's watchdog are only hang guards here, far past any real conversion,
    /// so the test does not depend on the machine's speed and stays in the main run.
    @Test func theHelperConvertsToJPEGWithThePureRustEncoder() async throws {
        let helper = InProcessHelper(DecoderService(watchdog: InProcessHelper.hangGuard))
        let jpeg = try await helper.engine(timeout: InProcessHelper.hangGuard).convert(
            Fixture.compressible, to: .jpeg, quality: .balanced, metadata: ScrunchCore.MetadataPolicy(), pureRustPNG: false,
            ownPNGQuantizer: false, pureRustWebP: false, pureRustJPEG: true
        )

        #expect(jpeg.starts(with: [0xFF, 0xD8, 0xFF]))
    }
}
