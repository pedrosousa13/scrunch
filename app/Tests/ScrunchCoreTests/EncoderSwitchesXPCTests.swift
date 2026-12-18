import Foundation
import ScrunchCore
import ScrunchDecoderProtocol
import Testing

/// The encoder switches (#198) cross XPC as one value: every field of every request that encodes
/// reaches the helper as the app sent it.
@Suite struct EncoderSwitchesXPCTests {
    @Test(arguments: EncoderSwitchesBitmaskTests.cases)
    func everyRequestCarriesEveryFieldToTheHelper(_ switches: ScrunchCore.EncoderSwitches) async {
        let helper = RecordsEncoderSwitches()
        let engine = InProcessHelper(helper).engine()
        let metadata = ScrunchCore.MetadataPolicy()

        _ = try? await engine.optimize(
            Fixture.compressible, quality: .balanced, metadata: metadata, budget: nil, encoders: switches
        )
        _ = try? await engine.optimizeFast(Fixture.compressible, metadata: metadata, encoders: switches)
        _ = try? await engine.convert(
            Fixture.photoJPEG, to: .png, quality: .balanced, metadata: metadata, encoders: switches
        )
        _ = try? await engine.fit(
            Fixture.compressible, under: 1000, as: .png, quality: .balanced, metadata: metadata, encoders: switches
        )
        _ = try? await engine.downscale(
            Fixture.compressible, cropTo: nil, toPercent: 50, longestSide: nil, quality: .balanced, metadata: metadata,
            encoders: switches
        )

        #expect(helper.encoders == Array(repeating: switches, count: 5))
    }
}

/// A helper that records the encoder switches (#198) of each request that has them, read back
/// from the bitmask that crossed XPC.
final class RecordsEncoderSwitches: NSObject, DecoderXPC, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [EncoderSwitches] = []
    var encoders: [EncoderSwitches] { lock.withLock { recorded } }

    private func record(_ bitmask: Int) {
        lock.withLock { recorded.append(EncoderSwitches(bitmask: bitmask)) }
    }

    func optimize(
        _ image: Data, id: UUID, quality: String, budgetMilliseconds: Int, removeLocation: Bool, keepOtherMetadata: Bool,
        encoders: Int, reply: @escaping @Sendable (Data?, Bool, NSNumber?, String?, String?) -> Void
    ) {
        record(encoders)
        reply(nil, false, nil, ScrunchDecoderProtocol.UnchangedReason.alreadyOptimal.rawValue, nil)
    }

    func fitUnder(
        _ image: Data, id: UUID, maxBytes: Int, format: String, quality: String, removeLocation: Bool,
        keepOtherMetadata: Bool, encoders: Int, reply: @escaping @Sendable (Data?, Bool, String?, String?) -> Void
    ) {
        record(encoders)
        reply(nil, false, FitReason.underLimit.rawValue, nil)
    }

    func cancelOptimize(id: UUID, reply: @escaping @Sendable () -> Void) { reply() }

    func optimizeFast(
        _ image: Data, removeLocation: Bool, keepOtherMetadata: Bool, encoders: Int,
        reply: @escaping @Sendable (Data?, Bool, NSNumber?, String?, String?) -> Void
    ) {
        record(encoders)
        reply(nil, false, nil, ScrunchDecoderProtocol.UnchangedReason.alreadyOptimal.rawValue, nil)
    }

    func convert(
        _ image: Data, id: UUID, format: String, quality: String, budgetMilliseconds: Int, removeLocation: Bool, keepOtherMetadata: Bool,
        encoders: Int, reply: @escaping @Sendable (Data?, String?, String?) -> Void
    ) {
        record(encoders)
        reply(Data([0x89, 0x50, 0x4E, 0x47]), nil, nil)
    }

    func exitIfIdle() {}

    func downscale(
        _ image: Data, cropX: Int, cropY: Int, cropWidth: Int, cropHeight: Int, percent: Int, longestSide: Int,
        quality: String, budgetMilliseconds: Int, removeLocation: Bool, keepOtherMetadata: Bool, encoders: Int,
        reply: @escaping @Sendable (Data?, Int, Int, Bool, String?) -> Void
    ) {
        record(encoders)
        reply(Data([0x89, 0x50, 0x4E, 0x47]), 1, 1, false, nil)
    }

    func shownSize(_ image: Data, reply: @escaping @Sendable (Int, Int, String?) -> Void) { reply(0, 0, "unused") }

    func shrinkVideo(_ request: VideoRequest, reply: @escaping @Sendable (VideoReply?, String?) -> Void) { reply(nil, "unused") }

    func convertVideoToGIF(_ request: VideoConvertRequest, reply: @escaping @Sendable (Int, String?) -> Void) { reply(0, "unused") }
    func convertVideoToWebM(_ request: VideoConvertRequest, reply: @escaping @Sendable (Int, String?) -> Void) { reply(0, "unused") }
    func removeAudio(_ request: AudioRemovalRequest, reply: @escaping @Sendable (Int, String?) -> Void) { reply(0, "unused") }

    func shrinkPDF(_ request: PDFRequest, reply: @escaping @Sendable (PDFReply?, String?) -> Void) { reply(nil, "unused") }
    func fitPDF(_ request: PDFRequest, maxBytes: Int, reply: @escaping @Sendable (PDFFitReply?, String?) -> Void) {
        reply(nil, "unused")
    }

    func decode(_ image: Data, reply: @escaping @Sendable (Data?, Int, Int, String?) -> Void) { reply(nil, 0, 0, "unused") }

    #if DEBUG
    func crashForTesting(reply: @escaping @Sendable () -> Void) {}
    func stallForTesting(seconds: Double, reply: @escaping @Sendable () -> Void) {}
    func processIDForTesting(reply: @escaping @Sendable (Int32) -> Void) {}
    func stallsInProgressForTesting(reply: @escaping @Sendable (Int) -> Void) {}
    func compressionsRunningForTesting(reply: @escaping @Sendable (Int) -> Void) {}
    #endif
}
