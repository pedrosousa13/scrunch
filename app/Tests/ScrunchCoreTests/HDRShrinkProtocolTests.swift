import Foundation
import ScrunchCore
import ScrunchDecoderService
import ScrunchEngine
import Synchronization
import Testing

/// What the app and the helper tell each other about HDR shrinking (#171), with the engine's
/// search stood in for: the "Shrink HDR images" flag on the way in, and on the way out which
/// HDR result came back.
@Suite struct HDRShrinkProtocolTests {
    /// The flag reaches the engine's options as the app sent it, on or off.
    @Test(arguments: [true, false])
    func theShrinkHDRFlagReachesTheEngine(shrinkHDR: Bool) async throws {
        let seen = Mutex<[Bool]>([])
        let service = DecoderService(watchdog: InProcessHelper.hangGuard, search: { input, options, _ in
            seen.withLock { $0.append(options.shrinkHdr) }
            return Self.result(input, reason: .alreadyOptimal, changed: false)
        })

        _ = try await InProcessHelper(service).engine()
            .optimize(Fixture.photoJPEG, quality: .balanced, metadata: ScrunchCore.MetadataPolicy(), budget: nil, encoders: EncoderSwitches(shrinkHDR: shrinkHDR))

        #expect(seen.withLock { $0 } == [shrinkHDR])
    }

    /// A conversion keeps the engine's default for HDR even when the switches it carries (#198)
    /// say not to shrink: only an optimize reads "Shrink HDR images".
    @Test func aConversionShrinksHDRWhateverTheSwitchSays() async throws {
        let seen = Mutex<[Bool]>([])
        let service = DecoderService(watchdog: InProcessHelper.hangGuard, conversion: { input, _, options in
            seen.withLock { $0.append(options.shrinkHdr) }
            return input
        })

        _ = try await InProcessHelper(service).engine().convert(
            Fixture.photoJPEG, to: .png, quality: .balanced, metadata: ScrunchCore.MetadataPolicy(),
            encoders: EncoderSwitches(shrinkHDR: false)
        )

        #expect(seen.withLock { $0 } == [true])
    }

    /// The reply says which HDR result came back, whatever its size: a shrunk HDR image is not
    /// told from a blanked one by being smaller (#171).
    @Test func theReplySaysWhetherAnHDRImageShrankWhateverItsSize() async throws {
        let input = Fixture.photoJPEG
        let sameSize = Data(repeating: 7, count: input.count)
        let smaller = Data(repeating: 7, count: input.count / 2)
        let engine = { (bytes: Data, reason: ScrunchEngine.UnchangedReason) in
            InProcessHelper(DecoderService(watchdog: InProcessHelper.hangGuard, search: { _, _, _ in
                Self.result(bytes, reason: reason, changed: true)
            })).engine()
        }

        let shrunk = try await engine(sameSize, .hdrShrunk).optimize(input, quality: .balanced, metadata: ScrunchCore.MetadataPolicy(), budget: nil)
        let blanked = try await engine(smaller, .hdr).optimize(input, quality: .balanced, metadata: ScrunchCore.MetadataPolicy(), budget: nil)

        #expect(shrunk == .hdrShrunk(sameSize, score: 100))
        #expect(blanked == .hdrMetadataRemoved(smaller))
    }

    /// A shrunk HDR image comes back with the engine's score of its primary image, for Compare
    /// (#153).
    @Test func aShrunkHDRImageComesBackWithTheEnginesScore() async throws {
        let smaller = Data(repeating: 7, count: Fixture.photoJPEG.count / 2)
        let service = DecoderService(watchdog: InProcessHelper.hangGuard, search: { _, _, _ in
            Self.result(smaller, reason: .hdrShrunk, changed: true, score: 83.5)
        })

        let outcome = try await InProcessHelper(service).engine()
            .optimize(Fixture.photoJPEG, quality: .balanced, metadata: ScrunchCore.MetadataPolicy(), budget: nil)

        #expect(outcome == .hdrShrunk(smaller, score: 83.5))
    }

    /// An engine result of `bytes` with `reason` and `score`.
    static func result(
        _ bytes: Data, reason: ScrunchEngine.UnchangedReason, changed: Bool, score: Double = 100
    ) -> OptimizeResult {
        let size = UInt64(bytes.count)
        let report = OptimizeReport(
            inputSize: size, outputSize: size, format: .jpeg, score: score, changed: changed, unchangedReason: reason, content: nil
        )
        return OptimizeResult(bytes: bytes, report: report, transparent: false)
    }
}
