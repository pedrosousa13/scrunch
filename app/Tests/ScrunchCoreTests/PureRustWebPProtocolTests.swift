import Foundation
import ScrunchCore
import ScrunchDecoderService
import ScrunchEngine
import Synchronization
import Testing

/// The "Pure-Rust WebP encoder" flag (#185) on its way from the app to the engine's conversion,
/// with the engine's conversion stood in for.
@Suite struct PureRustWebPProtocolTests {
    /// The flag reaches the engine's options as the app sent it, on or off.
    @Test(arguments: [true, false])
    func thePureRustWebPFlagReachesTheEngine(pureRustWebP: Bool) async throws {
        let seen = Mutex<[Bool]>([])
        let service = DecoderService(watchdog: InProcessHelper.hangGuard, conversion: { input, _, options in
            seen.withLock { $0.append(options.pureRustWebp) }
            return input
        })

        _ = try await InProcessHelper(service).engine().convert(
            Fixture.photoJPEG, to: .png, quality: .balanced, metadata: ScrunchCore.MetadataPolicy(), encoders: EncoderSwitches(pureRustWebP: pureRustWebP)
        )

        #expect(seen.withLock { $0 } == [pureRustWebP])
    }

    /// An optimize encodes WebP with libwebp (#162) even when the switches it carries (#198) say
    /// otherwise: only a conversion reads the flag.
    @Test func anOptimizeKeepsLibwebpWhateverTheSwitchSays() async throws {
        let seen = Mutex<[Bool]>([])
        let service = DecoderService(watchdog: InProcessHelper.hangGuard, search: { input, options, _ in
            seen.withLock { $0.append(options.pureRustWebp) }
            return HDRShrinkProtocolTests.result(input, reason: .alreadyOptimal, changed: false)
        })

        _ = try await InProcessHelper(service).engine().optimize(
            Fixture.compressible, quality: .balanced, metadata: ScrunchCore.MetadataPolicy(), budget: nil,
            encoders: EncoderSwitches(pureRustWebP: true)
        )

        #expect(seen.withLock { $0 } == [false])
    }

    /// A fit under encodes WebP with libwebp and shrinks an HDR JPEG, as an optimize does, even
    /// when the switches it carries (#198) say otherwise.
    @Test func aFitUnderKeepsLibwebpAndShrinksHDRWhateverTheSwitchesSay() async throws {
        let seen = Mutex<[[Bool]]>([])
        let service = DecoderService(watchdog: InProcessHelper.hangGuard, conversion: { _, _, options in
            seen.withLock { $0.append([options.shrinkHdr, options.pureRustWebp]) }
            return Data([0])
        })

        _ = try? await InProcessHelper(service).engine().fit(
            Fixture.photoWebP, under: Fixture.photoWebP.count * 10, as: .webp, quality: .balanced,
            metadata: ScrunchCore.MetadataPolicy(), encoders: EncoderSwitches(shrinkHDR: false, pureRustWebP: true)
        )

        #expect(seen.withLock { $0 } == [[true, false]])
    }

    /// A downscale encodes WebP with libwebp and keeps the HDR default, as an optimize does, even
    /// when the switches it carries (#198) say otherwise.
    @Test func aDownscaleKeepsLibwebpAndTheHDRDefaultWhateverTheSwitchesSay() async throws {
        let seen = Mutex<[[Bool]]>([])
        let service = DecoderService(watchdog: InProcessHelper.hangGuard, conversion: { _, _, options in
            seen.withLock { $0.append([options.shrinkHdr, options.pureRustWebp]) }
            return Fixture.photoWebP
        })

        _ = try? await InProcessHelper(service).engine().downscale(
            Fixture.photoWebP, cropTo: nil, toPercent: 50, longestSide: nil, quality: .balanced,
            metadata: ScrunchCore.MetadataPolicy(), encoders: EncoderSwitches(shrinkHDR: false, pureRustWebP: true)
        )

        #expect(seen.withLock { $0 } == [[true, false]])
    }
}
