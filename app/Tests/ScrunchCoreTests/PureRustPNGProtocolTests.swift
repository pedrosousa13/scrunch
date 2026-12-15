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
            Fixture.compressible, quality: .balanced, metadata: ScrunchCore.MetadataPolicy(), budget: nil, encoders: EncoderSwitches(pureRustPNG: pureRustPNG)
        )

        #expect(seen.withLock { $0 } == [pureRustPNG])
    }

    /// The first tier and a conversion send the flag to the helper too.
    @Test(arguments: [true, false])
    func theFirstTierAndAConversionSendTheFlag(pureRustPNG: Bool) async throws {
        let helper = RecordsEncoderSwitches()
        let engine = InProcessHelper(helper).engine()

        _ = try await engine.optimizeFast(Fixture.compressible, metadata: ScrunchCore.MetadataPolicy(), encoders: EncoderSwitches(pureRustPNG: pureRustPNG))
        _ = try await engine.convert(
            Fixture.photoJPEG, to: .png, quality: .balanced, metadata: ScrunchCore.MetadataPolicy(), encoders: EncoderSwitches(pureRustPNG: pureRustPNG)
        )

        #expect(helper.encoders.map(\.pureRustPNG) == [pureRustPNG, pureRustPNG])
    }
}
