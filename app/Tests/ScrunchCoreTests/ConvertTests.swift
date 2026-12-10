import Foundation
@testable import ScrunchCore
import Testing

/// Convert (#122) on the capsule: the run's original is converted to another format at the run's
/// preset, with the conversion a file saved in another format gets (#159), and written where the
/// run wrote its result, as Fit under (#121) writes it. The capsule's Convert comes from the
/// run's `ResultDownscaler`, made as the app makes it, with `CappingEngine` for the engine.
@Suite struct ConvertTests {
    /// A PNG signature, so the clipboard and a file read it as a PNG.
    private static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(repeating: 1, count: 92)
    /// A JPEG signature, so a file of it reads as a JPEG.
    private static let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0]) + Data(repeating: 1, count: 96)
    private static let size = PixelSize(width: 1000, height: 800)

    private let settings = ResultDownscaler.Settings(
        metadata: MetadataPolicy(), pureRustPNG: false, ownPNGQuantizer: false, pureRustJPEG: false, keepFileAttributes: false
    )

    /// A clipboard run on a copied PNG and the capsule's downscaler for it.
    private struct Clipboard {
        let pasteboard: FakePasteboard
        let original: OriginalKeeper
        let downscaler: ResultDownscaler
    }

    private func clipboardRun(_ engine: CappingEngine, quality: QualityPreset = .balanced) async throws -> Clipboard {
        let pasteboard = FakePasteboard(png: Self.png)
        let original = OriginalKeeper(pasteboard: pasteboard)
        let outcome = await ClipboardOptimizer(
            pasteboard: pasteboard, engine: engine, original: original, metadata: MetadataPolicy(), shrinkHDR: true,
            pureRustPNG: false, ownPNGQuantizer: false, pureRustJPEG: false
        ).run(quality: quality)
        let downscaler = try #require(ResultDownscaler(
            for: outcome, userFileRuns: [], fileSource: nil, clipboard: original,
            backups: BackupStore(directory: URL(filePath: NSTemporaryDirectory()).appending(path: UUID().uuidString)),
            engine: engine, settings: settings
        ))
        return Clipboard(pasteboard: pasteboard, original: original, downscaler: downscaler)
    }

    @Test func aCopiedPNGConvertedToWebPPutsAWebPOnTheClipboardAndUndoPutsThePNGBack() async throws {
        let engine = CappingEngine(size: Self.size)
        let run = try await clipboardRun(engine)

        let result = await run.downscaler.convert(to: .webp)

        #expect(result == .converted(before: Self.png.count, after: CappingEngine.converted.count, from: .png, to: .webp, dimensions: nil))
        #expect(await run.pasteboard.image == CappingEngine.converted)
        #expect(await run.pasteboard.imageType == .webp)
        // From the run's original, not from the shrunk result.
        #expect(await engine.requests.last == .convert(Self.png, to: .webp))

        #expect(await run.original.restore())

        #expect(await run.pasteboard.image == Self.png)
        #expect(await run.pasteboard.imageType == .png)
    }
}
