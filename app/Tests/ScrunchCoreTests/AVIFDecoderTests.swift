import CoreGraphics
import Foundation
import ImageIO
import ScrunchDecoderProtocol
import ScrunchDecoderService
import ScrunchEngine
import Synchronization
import Testing

/// AVIF input (#163) in the decoder helper: decoded with ImageIO there, and only there, and
/// encoded again by the engine's AVIF encoder (ravif).
@Suite struct AVIFDecoderTests {
    let heic = HEICDecoderTests()

    func decode(_ image: Data) async -> (rgba: [UInt8], width: Int, height: Int, error: String?) {
        await heic.decode(image)
    }

    func optimize(
        _ image: Data, quality: QualityPreset, removeLocation: Bool = true, keepOther: Bool = false
    ) async -> (data: Data?, reason: String?, error: String?) {
        await heic.optimize(image, quality: quality, removeLocation: removeLocation, keepOther: keepOther)
    }

    static func properties(_ image: Data) -> [CFString: Any] { HEICDecoderTests.properties(image) }

    @Test func anAVIFDecodesToItsStoredSizeAndColors() async throws {
        let decoded = await decode(Fixture.photoAVIF)

        #expect(decoded.error == nil)
        // The stored pixels, not turned by the orientation, as for PNG and JPEG.
        #expect((decoded.width, decoded.height) == (256, 192))
        #expect(decoded.rgba.count == 256 * 192 * 4)
        // In the image's own color space, Display P3: the HEIC's squares, kept losslessly.
        #expect(HEICDecoderTests.near(HEICDecoderTests.pixel(decoded.rgba, width: 256, 8, 8), [191, 64, 64, 255]))
        #expect(HEICDecoderTests.near(HEICDecoderTests.pixel(decoded.rgba, width: 256, 247, 8), [64, 64, 191, 255]))
        let source = await decode(Fixture.photoHEIC)
        // At most 1: the HEIC's own decode rounds by 1 on some macOS versions (CI).
        #expect(HEICDecoderTests.largestDifference(source.rgba, decoded.rgba) <= 1)
    }

    /// At Lossless an AVIF is not encoded again: ravif has no lossless mode, and Lossless never
    /// loses detail (as a HEIC at Lossless, #161). ImageIO cannot rewrite an AVIF's metadata
    /// without decoding it, so there is no lossless step either: the AVIF stays as it is, and the
    /// engine's encoder is never asked.
    @Test func atLosslessAnAVIFStaysAsItIs() async throws {
        let encoded = Mutex(0)
        let service = DecoderService(watchdog: InProcessHelper.hangGuard, conversion: { input, format, options in
            encoded.withLock { $0 += 1 }
            return try ScrunchEngine.convert(input: input, format: format, options: options)
        })
        let (data, reason, error) = await withCheckedContinuation { done in
            DispatchQueue.global().async {
                service.optimize(
                    Fixture.photoAVIF, id: UUID(), quality: QualityPreset.lossless.rawValue,
                    budgetMilliseconds: DecoderHelper.noBudget, removeLocation: true, keepOtherMetadata: false,
                    shrinkHDR: true, pureRustPNG: false, ownPNGQuantizer: false, pureRustJPEG: false
                ) { done.resume(returning: ($0, $3, $4)) }
            }
        }

        #expect(data == nil && error == nil)
        #expect(reason == UnchangedReason.alreadyOptimal.rawValue)
        #expect(encoded.withLock { $0 } == 0)
    }

    /// At Balanced and Smallest the engine's quality search picks the ravif quality: smaller than
    /// the original, and an AVIF that looks the same.
    @Test(arguments: [QualityPreset.balanced, .smallest])
    func aLossyPresetEncodesTheAVIFAgainSmaller(_ quality: QualityPreset) async throws {
        let shrunk = try #require(await optimize(Fixture.photoAVIF, quality: quality).data)

        #expect(shrunk.count < Fixture.photoAVIF.count)
        #expect(HEICDecoderTests.type(shrunk) == ImageType.avif.rawValue)
        let (before, after) = (await decode(Fixture.photoAVIF), await decode(shrunk))
        #expect((after.width, after.height) == (192, 256))
        // The middle of the image: stored (128, 96) shows at upright (95, 128).
        let middle = HEICDecoderTests.pixel(after.rgba, width: 192, 95, 128)
        #expect(HEICDecoderTests.near(middle, HEICDecoderTests.pixel(before.rgba, width: 256, 128, 96), tolerance: 12))
    }

    /// The color profile stays: the red square shows in the same color, which it would not as
    /// sRGB, since it is a Display P3 color. So does the orientation: the pixels are turned
    /// upright, so the image shows as it did.
    @Test(arguments: [QualityPreset.balanced, .smallest])
    func theColorProfileAndOrientationAreKept(_ quality: QualityPreset) async throws {
        let shrunk = try #require(await optimize(Fixture.photoAVIF, quality: quality).data)

        let red = WebPDecoderTests.shownInSRGB(Fixture.photoAVIF, 8, 8)
        #expect(!HEICDecoderTests.near(red, [191, 64, 64, 255], tolerance: 8), "\(red)")
        // Stored (8, 8) shows at upright (183, 8).
        #expect(HEICDecoderTests.near(WebPDecoderTests.shownInSRGB(shrunk, 183, 8), red, tolerance: 6))
        #expect((Self.properties(shrunk)[kCGImagePropertyProfileName] as? String) != nil)
        #expect(WebPDecoderTests.shownSize(Fixture.photoAVIF) == (192, 256))
        #expect(WebPDecoderTests.shownSize(shrunk) == (192, 256))
    }

    @Test(arguments: [QualityPreset.balanced, .smallest])
    func removeLocationRemovesTheGPSDataAndOtherMetadataGoesByDefault(_ quality: QualityPreset) async throws {
        #expect(Fixture.hasLocation(Fixture.photoAVIF))

        let shrunk = try #require(await optimize(Fixture.photoAVIF, quality: quality).data)

        #expect(!Fixture.hasLocation(shrunk))
        #expect((Self.properties(shrunk)[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifLensModel] == nil)
    }

    @Test func keepOtherMetadataKeepsAllButTheLocation() async throws {
        let shrunk = try #require(await optimize(Fixture.photoAVIF, quality: .balanced, keepOther: true).data)

        #expect(!Fixture.hasLocation(shrunk))
        let exif = Self.properties(shrunk)[kCGImagePropertyExifDictionary] as? [CFString: Any]
        #expect(exif?[kCGImagePropertyExifLensModel] as? String == "Test lens")
    }

    /// **Keep other metadata** keeps the XMP as it does for a JPEG, the location removed from it;
    /// by default it goes.
    @Test(arguments: [QualityPreset.balanced, .smallest])
    func keepOtherMetadataKeepsTheXMP(_ quality: QualityPreset) async throws {
        #expect(WebPDecoderTests.keyword(Fixture.photoAVIF) == "Test keyword")

        let kept = try #require(await optimize(Fixture.photoAVIF, quality: quality, keepOther: true).data)
        #expect(WebPDecoderTests.keyword(kept) == "Test keyword")
        #expect(!Fixture.hasLocation(kept))
        #expect(WebPDecoderTests.shownSize(kept) == (192, 256))

        let removed = try #require(await optimize(Fixture.photoAVIF, quality: quality).data)
        #expect(WebPDecoderTests.keyword(removed) == nil)
    }

    @Test func withRemoveLocationOffTheLocationStays() async throws {
        let shrunk = try #require(await optimize(Fixture.photoAVIF, quality: .balanced, removeLocation: false).data)

        #expect(Fixture.hasLocation(shrunk))
    }

    /// An animated AVIF stays as it is ("Skipped: animated image"): Scrunch keeps no single frame.
    @Test func anAnimatedAVIFStaysAsItIs() async {
        for quality in QualityPreset.allCases {
            let (data, reason, error) = await optimize(Fixture.animatedAVIF, quality: quality)

            #expect(data == nil && error == nil)
            #expect(reason == UnchangedReason.animated.rawValue)
        }
    }

    /// An HDR AVIF stays as it is ("Skipped: HDR image"): the engine's AVIF encoder takes 8-bit
    /// pixels, so encoding it again would flatten it.
    @Test func anHDRAVIFStaysAsItIs() async {
        for quality in QualityPreset.allCases {
            let (data, reason, error) = await optimize(Fixture.hdrAVIF, quality: quality)

            #expect(data == nil && error == nil)
            #expect(reason == UnchangedReason.hdr.rawValue)
        }
    }

    /// An AVIF has no fast lossless step: the first tier gives no result, and the final tier does
    /// the work.
    @Test func theFirstTierLeavesAnAVIFAsItIs() async {
        let (data, reason, error) = await heic.optimizeFast(Fixture.photoAVIF)

        #expect(data == nil && error == nil)
        #expect(reason == UnchangedReason.alreadyOptimal.rawValue)
    }

    /// With another output format (#159), the engine's encoder for it makes the file, from the
    /// pixels the helper decoded: turned upright by the orientation, without the location.
    @Test(arguments: [ImageType.png, .jpeg, .webp])
    func anAVIFConvertsToAnotherFormat(_ format: ImageType) async throws {
        let (data, reason, error) = await heic.convert(Fixture.photoAVIF, to: format)

        let converted = try #require(data, "\(String(describing: reason)) \(String(describing: error))")
        #expect(HEICDecoderTests.type(converted) == format.rawValue)
        #expect(!Fixture.hasLocation(converted))
        #expect(WebPDecoderTests.shownSize(converted) == (192, 256))
    }

    /// An animated or HDR AVIF is not converted either: another format would cut it to one frame
    /// or flatten it.
    @Test func anAnimatedOrHDRAVIFIsNotConverted() async {
        for (image, expected) in [(Fixture.animatedAVIF, UnchangedReason.animated), (Fixture.hdrAVIF, .hdr)] {
            let (data, reason, error) = await heic.convert(image, to: .png)

            #expect(data == nil && error == nil)
            #expect(reason == expected.rawValue)
        }
    }

    @Test func aTruncatedAVIFIsAnErrorNotACrash() async {
        let truncated = Fixture.photoAVIF.prefix(Fixture.photoAVIF.count / 2)

        #expect(await optimize(truncated, quality: .balanced).error != nil)
        #expect(await decode(truncated).error != nil)
    }

    /// The AVIF files of the engine's fuzz corpus, as the helper reads them: every request
    /// answers, with an image, a reason or an error, and never crashes the helper.
    @Test func everyAVIFInTheFuzzCorpusIsAnsweredWithoutACrash() async throws {
        let corpus = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../../engine/fuzz/corpus/untrusted_input").standardized
        let files = try FileManager.default.contentsOfDirectory(at: corpus, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "avif" }
        #expect(files.count >= 4)
        for file in files {
            let image = try Data(contentsOf: file)
            for quality in QualityPreset.allCases {
                let (data, reason, error) = await optimize(image, quality: quality)
                #expect((data != nil) != (reason != nil || error != nil), "\(file.lastPathComponent)")
            }
            let (data, reason, error) = await heic.convert(image, to: .png)
            #expect((data != nil) != (reason != nil || error != nil), "\(file.lastPathComponent)")
            _ = await decode(image)
        }
    }
}
