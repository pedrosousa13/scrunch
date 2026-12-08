import CoreGraphics
import Foundation
import ImageIO
import ScrunchDecoderProtocol
@testable import ScrunchDecoderService
import ScrunchEngine
import Testing

/// TIFF input (#164) in the decoder helper: decoded with ImageIO there, and only there, and
/// written again by ImageIO as a TIFF with lossless compression.
@Suite struct TIFFDecoderTests {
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

    static func lensModel(_ image: Data) -> String? {
        (properties(image)[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifLensModel] as? String
    }

    @Test func aTIFFDecodesToItsStoredSizeAndColors() async throws {
        let decoded = await decode(Fixture.photoTIFF)

        #expect(decoded.error == nil)
        // The stored pixels, not turned by the orientation, as for PNG and JPEG.
        #expect((decoded.width, decoded.height) == (256, 192))
        #expect(decoded.rgba.count == 256 * 192 * 4)
        // In the image's own profile, Display P3: the HEIC's squares, kept losslessly.
        #expect(HEICDecoderTests.near(HEICDecoderTests.pixel(decoded.rgba, width: 256, 8, 8), [191, 64, 64, 255]))
        #expect(HEICDecoderTests.near(HEICDecoderTests.pixel(decoded.rgba, width: 256, 247, 8), [64, 64, 191, 255]))
        let source = await decode(Fixture.photoHEIC)
        // At most 1: the HEIC's own decode rounds by 1 on some macOS versions (CI).
        #expect(HEICDecoderTests.largestDifference(source.rgba, decoded.rgba) <= 1)
    }

    /// With "Same as original", a TIFF stays a TIFF at every preset: written again with lossless
    /// compression, smaller, with every pixel as it was.
    @Test(arguments: QualityPreset.allCases)
    func aTIFFStaysATIFFWithEveryPixel(_ quality: QualityPreset) async throws {
        let (data, reason, error) = await optimize(Fixture.photoTIFF, quality: quality)

        let shrunk = try #require(data, "\(String(describing: reason)) \(String(describing: error))")
        #expect(shrunk.count < Fixture.photoTIFF.count)
        #expect(HEICDecoderTests.type(shrunk) == ImageType.tiff.rawValue)
        #expect(ImageType(signatureOf: shrunk) == .tiff)
        let tiff = Self.properties(shrunk)[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        // LZW or Deflate (Adobe), both lossless.
        #expect([5, 8].contains(tiff?[kCGImagePropertyTIFFCompression] as? Int))
        let (before, after) = (await decode(Fixture.photoTIFF), await decode(shrunk))
        #expect((after.width, after.height) == (256, 192))
        #expect(before.rgba == after.rgba)
    }

    /// The first image of `tiff`, as ImageIO decodes it.
    static func image(_ tiff: Data) throws -> CGImage {
        let source = try #require(CGImageSourceCreateWithData(tiff as CFData, nil))
        return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    /// A TIFF with 16 bits per sample keeps them: the output has the same raw samples.
    @Test func a16BitTIFFKeepsEverySample() async throws {
        let before = try Self.image(Fixture.photo16BitTIFF)
        let samples = try #require(before.dataProvider?.data as Data?)
        #expect(before.bitsPerComponent == 16)
        // Samples that 8 bits cannot hold: not a multiple of 257, as 8-bit samples widened are.
        #expect(samples.withUnsafeBytes { $0.bindMemory(to: UInt16.self).contains { $0 % 257 != 0 } })

        let (data, reason, error) = await optimize(Fixture.photo16BitTIFF, quality: .smallest)
        let shrunk = try #require(data, "\(String(describing: reason)) \(String(describing: error))")

        #expect(shrunk.count < Fixture.photo16BitTIFF.count)
        let after = try Self.image(shrunk)
        #expect(after.bitsPerComponent == 16)
        #expect(Self.properties(shrunk)[kCGImagePropertyDepth] as? Int == 16)
        #expect(after.dataProvider?.data as Data? == samples)
    }

    /// The **Color profile** is kept when there is one, and none is added when there is none:
    /// ImageIO would write the profile it decodes an untagged CMYK file with, 58 KB.
    @Test func aTIFFWithNoProfileGetsNone() async throws {
        #expect(Self.properties(Fixture.untaggedCMYKTIFF)[kCGImagePropertyProfileName] == nil)

        let shrunk = try #require(await optimize(Fixture.untaggedCMYKTIFF, quality: .balanced).data)

        #expect(shrunk.count < Fixture.untaggedCMYKTIFF.count)
        #expect(Self.properties(shrunk)[kCGImagePropertyProfileName] == nil)
        #expect(Self.properties(shrunk)[kCGImagePropertyColorModel] as? String == "CMYK")
        let (before, after) = (try Self.image(Fixture.untaggedCMYKTIFF), try Self.image(shrunk))
        #expect(after.dataProvider?.data as Data? == before.dataProvider?.data as Data?)
    }

    /// The compression of `tiff`'s first image.
    static func compression(_ tiff: Data) -> Int? {
        (properties(tiff)[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFCompression] as? Int
    }

    /// LZW is written first, then Deflate, which is the smaller for the test photo. With the
    /// budget gone or the shrink cancelled after LZW, Deflate is not written, and LZW's result is
    /// kept: the best so far.
    @Test func pastTheBudgetOrCancelledTheFirstCompressionIsKept() throws {
        let policy = ScrunchEngine.MetadataPolicy(removeLocation: true, keepOther: false)
        func shrunk(budget: UInt64?, cancelled: Bool) throws -> Data {
            let cancellation = Cancellation()
            if cancelled { cancellation.cancel() }
            let outcome = try TIFF.optimize(
                Fixture.photoTIFF, policy: policy, budgetMilliseconds: budget, cancellation: cancellation
            )
            guard case let .shrunk(data, _) = outcome else { throw Failure(outcome: "\(outcome)") }
            return data
        }
        struct Failure: Error { let outcome: String }

        #expect(Self.compression(try shrunk(budget: nil, cancelled: false)) == 8)
        #expect(Self.compression(try shrunk(budget: 60_000, cancelled: false)) == 8)
        for lzw in [try shrunk(budget: 0, cancelled: false), try shrunk(budget: nil, cancelled: true)] {
            #expect(Self.compression(lzw) == 5)
            #expect(lzw.count < Fixture.photoTIFF.count)
        }
    }

    /// The color profile and the orientation stay as they were, the pixels not turned.
    @Test(arguments: QualityPreset.allCases)
    func theColorProfileAndOrientationAreKept(_ quality: QualityPreset) async throws {
        let shrunk = try #require(await optimize(Fixture.photoTIFF, quality: quality).data)

        let properties = Self.properties(shrunk)
        #expect(properties[kCGImagePropertyProfileName] as? String == "Display P3")
        #expect(properties[kCGImagePropertyOrientation] as? Int == 6)
        #expect(WebPDecoderTests.shownSize(shrunk) == (192, 256))
    }

    @Test(arguments: QualityPreset.allCases)
    func removeLocationRemovesTheGPSDataAndOtherMetadataGoesByDefault(_ quality: QualityPreset) async throws {
        #expect(Fixture.hasLocation(Fixture.photoTIFF))
        #expect(Self.lensModel(Fixture.photoTIFF) == "Test lens")

        let shrunk = try #require(await optimize(Fixture.photoTIFF, quality: quality).data)

        #expect(!Fixture.hasLocation(shrunk))
        #expect(Fixture.locationTags(shrunk).isEmpty)
        #expect(Self.lensModel(shrunk) == nil)
        #expect(WebPDecoderTests.keyword(shrunk) == nil)
    }

    /// **Keep other metadata** keeps the EXIF and the XMP as it does for a JPEG, the location
    /// removed from them.
    @Test(arguments: QualityPreset.allCases)
    func keepOtherMetadataKeepsAllButTheLocation(_ quality: QualityPreset) async throws {
        #expect(WebPDecoderTests.keyword(Fixture.photoTIFF) == "Test keyword")

        let shrunk = try #require(await optimize(Fixture.photoTIFF, quality: quality, keepOther: true).data)

        #expect(!Fixture.hasLocation(shrunk))
        #expect(Self.lensModel(shrunk) == "Test lens")
        #expect(WebPDecoderTests.keyword(shrunk) == "Test keyword")
        #expect(Self.properties(shrunk)[kCGImagePropertyOrientation] as? Int == 6)
        let (before, after) = (await decode(Fixture.photoTIFF), await decode(shrunk))
        #expect(before.rgba == after.rgba)
    }

    @Test func withRemoveLocationOffTheLocationStays() async throws {
        let shrunk = try #require(await optimize(Fixture.photoTIFF, quality: .balanced, removeLocation: false).data)

        #expect(Fixture.hasLocation(shrunk))
    }

    /// A TIFF that no lossless compression makes smaller stays as it is: an uncompressed TIFF of
    /// random pixels.
    @Test func aTIFFThatDoesNotGetSmallerStaysAsItIs() async {
        let (width, height) = (64, 64)
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        let bytes = context.data!.bindMemory(to: UInt8.self, capacity: width * height * 4)
        var random = Seeded(state: 164)
        for index in 0..<(width * height * 4) { bytes[index] = UInt8.random(in: 0...255, using: &random) }
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, ImageType.tiff.rawValue as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        #expect(CGImageDestinationFinalize(destination))

        let (data, reason, error) = await optimize(output as Data, quality: .balanced)

        #expect(data == nil && error == nil)
        #expect(reason == UnchangedReason.alreadyOptimal.rawValue)
    }

    /// A multi-page TIFF stays as it is ("Skipped: multi-page image"): Scrunch keeps no single
    /// page.
    @Test func aMultiPageTIFFStaysAsItIs() async {
        for quality in QualityPreset.allCases {
            let (data, reason, error) = await optimize(Fixture.multipageTIFF, quality: quality)

            #expect(data == nil && error == nil)
            #expect(reason == UnchangedReason.multiPage.rawValue)
        }
        let (data, reason, error) = await heic.convert(Fixture.multipageTIFF, to: .webp)
        #expect(data == nil && error == nil)
        #expect(reason == UnchangedReason.multiPage.rawValue)
    }

    /// A TIFF with a PQ profile (BT.2100) is an HDR image: it stays as it is ("Skipped: HDR
    /// image"), and another format would flatten it.
    @Test func anHDRTIFFStaysAsItIs() async throws {
        let source = try #require(CGImageSourceCreateWithData(Fixture.photoTIFF as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil)?
            .copy(colorSpace: CGColorSpace(name: CGColorSpace.itur_2100_PQ)!))
        let output = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(output, ImageType.tiff.rawValue as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        let hdr = output as Data

        for quality in QualityPreset.allCases {
            let (data, reason, error) = await optimize(hdr, quality: quality)
            #expect(data == nil && error == nil)
            #expect(reason == UnchangedReason.hdr.rawValue)
        }
        let (data, reason, error) = await heic.convert(hdr, to: .webp)
        #expect(data == nil && error == nil)
        #expect(reason == UnchangedReason.hdr.rawValue)
    }

    /// A TIFF has no fast lossless step (ADR-0002): its compression takes longer than the first
    /// tier allows on a 12 MP image, so the first tier gives no result.
    @Test func theFirstTierLeavesATIFFAsItIs() async {
        let (data, reason, error) = await heic.optimizeFast(Fixture.photoTIFF)

        #expect(data == nil && error == nil)
        #expect(reason == UnchangedReason.alreadyOptimal.rawValue)
    }

    /// With another output format (#159), the engine's encoder for it makes the file, from the
    /// pixels the helper decoded: turned upright by the orientation, without the location.
    @Test(arguments: [ImageType.webp, .png, .jpeg, .avif])
    func aTIFFConvertsToAnotherFormat(_ format: ImageType) async throws {
        let (data, reason, error) = await heic.convert(Fixture.photoTIFF, to: format)

        let converted = try #require(data, "\(String(describing: reason)) \(String(describing: error))")
        #expect(HEICDecoderTests.type(converted) == format.rawValue)
        #expect(!Fixture.hasLocation(converted))
        #expect(WebPDecoderTests.shownSize(converted) == (192, 256))
    }

    @Test func aTruncatedTIFFIsAnErrorNotACrash() async throws {
        let corpus = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../../engine/fuzz/corpus/untrusted_input").standardized
        // Its directory comes first, so ImageIO would read it, the missing pixels gray.
        let truncated = try Data(contentsOf: corpus.appending(path: "truncated.tiff"))

        #expect(await optimize(truncated, quality: .balanced).error != nil)
        #expect(await decode(truncated).error != nil)
        #expect(await heic.convert(truncated, to: .webp).error != nil)
    }

    /// The TIFF files of the engine's fuzz corpus, as the helper reads them: every request
    /// answers, with an image, a reason or an error, and never crashes the helper.
    @Test func everyTIFFInTheFuzzCorpusIsAnsweredWithoutACrash() async throws {
        let corpus = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../../engine/fuzz/corpus/untrusted_input").standardized
        let files = try FileManager.default.contentsOfDirectory(at: corpus, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "tiff" }
        #expect(files.count >= 6)
        for file in files {
            let image = try Data(contentsOf: file)
            for quality in QualityPreset.allCases {
                let (data, reason, error) = await optimize(image, quality: quality)
                #expect((data != nil) != (reason != nil || error != nil), "\(file.lastPathComponent)")
            }
            let (data, reason, error) = await heic.convert(image, to: .webp)
            #expect((data != nil) != (reason != nil || error != nil), "\(file.lastPathComponent)")
            _ = await decode(image)
        }
    }
}
