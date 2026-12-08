import CoreGraphics
import Foundation
import ImageIO
import ScrunchDecoderProtocol
import ScrunchDecoderService
import Testing

/// WebP input (#162) in the decoder helper: decoded with ImageIO there, and only there, and
/// encoded again by the engine's WebP encoder.
@Suite struct WebPDecoderTests {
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

    /// The displayed size: the stored size, turned by the EXIF orientation.
    static func shownSize(_ image: Data) -> (Int, Int) {
        let properties = properties(image)
        let (width, height) = (properties[kCGImagePropertyPixelWidth] as? Int ?? 0, properties[kCGImagePropertyPixelHeight] as? Int ?? 0)
        return (5...8).contains(properties[kCGImagePropertyOrientation] as? Int ?? 1) ? (height, width) : (width, height)
    }

    @Test func aWebPDecodesToItsStoredSizeAndColors() async throws {
        let decoded = await decode(Fixture.photoWebP)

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

    /// At Lossless the engine encodes lossless WebP: smaller than the input, still WebP, and
    /// every pixel as it was, once turned upright by the orientation (6: the stored image turned
    /// 90° clockwise). libwebp's lossless encode is exact, so the bound is zero.
    @Test func atLosslessAWebPKeepsEveryPixel() async throws {
        let (data, reason, error) = await optimize(Fixture.photoWebP, quality: .lossless)

        let shrunk = try #require(data, "\(String(describing: reason)) \(String(describing: error))")
        #expect(shrunk.count < Fixture.photoWebP.count)
        #expect(HEICDecoderTests.type(shrunk) == ImageType.webp.rawValue)
        let (before, after) = (await decode(Fixture.photoWebP), await decode(shrunk))
        #expect(after.error == nil)
        #expect((after.width, after.height) == (192, 256))
        var largest = 0
        for y in 0..<256 {
            for x in 0..<192 {
                // Upright (x, y) shows the stored pixel (y, 191 - x).
                let stored = HEICDecoderTests.pixel(before.rgba, width: 256, y, 191 - x)
                let shown = HEICDecoderTests.pixel(after.rgba, width: 192, x, y)
                largest = max(largest, zip(stored, shown).map { abs($0 - $1) }.max() ?? 0)
            }
        }
        #expect(largest == 0)
    }

    /// At Balanced and Smallest the engine's quality search picks the WebP quality: smaller than
    /// the Lossless result, and a WebP that looks the same.
    @Test(arguments: [QualityPreset.balanced, .smallest])
    func aLossyPresetEncodesTheWebPAgainSmaller(_ quality: QualityPreset) async throws {
        let lossless = try #require(await optimize(Fixture.photoWebP, quality: .lossless).data)
        let shrunk = try #require(await optimize(Fixture.photoWebP, quality: quality).data)

        #expect(shrunk.count < lossless.count)
        #expect(HEICDecoderTests.type(shrunk) == ImageType.webp.rawValue)
        let (before, after) = (await decode(Fixture.photoWebP), await decode(shrunk))
        #expect((after.width, after.height) == (192, 256))
        // The middle of the image: stored (128, 96) shows at upright (95, 128).
        let middle = HEICDecoderTests.pixel(after.rgba, width: 192, 95, 128)
        #expect(HEICDecoderTests.near(middle, HEICDecoderTests.pixel(before.rgba, width: 256, 128, 96), tolerance: 12))
    }

    /// The pixel at `x`, `y` (from the top left of the stored image) as it shows in sRGB: drawn
    /// with its color profile into an sRGB context.
    static func shownInSRGB(_ image: Data, _ x: Int, _ y: Int) -> [Int] {
        let decoded = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(image as CFData, nil)!, 0, nil)!
        let (width, height) = (decoded.width, decoded.height)
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.draw(decoded, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = UnsafeBufferPointer(start: context.data!.assumingMemoryBound(to: UInt8.self), count: width * height * 4)
        return HEICDecoderTests.pixel(Array(pixels), width: width, x, y)
    }

    /// The color profile stays: the red square shows in the same color, which it would not as
    /// sRGB, since it is a Display P3 color. So does the orientation: the pixels are turned
    /// upright, so the image shows as it did.
    @Test(arguments: [QualityPreset.lossless, .balanced, .smallest])
    func theColorProfileAndOrientationAreKept(_ quality: QualityPreset) async throws {
        let shrunk = try #require(await optimize(Fixture.photoWebP, quality: quality).data)

        let red = Self.shownInSRGB(Fixture.photoWebP, 8, 8)
        #expect(!HEICDecoderTests.near(red, [191, 64, 64, 255], tolerance: 8), "\(red)")
        // Stored (8, 8) shows at upright (183, 8).
        #expect(HEICDecoderTests.near(Self.shownInSRGB(shrunk, 183, 8), red, tolerance: 4))
        #expect((Self.properties(shrunk)[kCGImagePropertyProfileName] as? String) != nil)
        #expect(Self.shownSize(Fixture.photoWebP) == (192, 256))
        #expect(Self.shownSize(shrunk) == (192, 256))
    }

    @Test(arguments: [QualityPreset.lossless, .balanced])
    func removeLocationRemovesTheGPSDataAndOtherMetadataGoesByDefault(_ quality: QualityPreset) async throws {
        #expect(Fixture.hasLocation(Fixture.photoWebP))

        let shrunk = try #require(await optimize(Fixture.photoWebP, quality: quality).data)

        #expect(!Fixture.hasLocation(shrunk))
        #expect((Self.properties(shrunk)[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifLensModel] == nil)
    }

    @Test func keepOtherMetadataKeepsAllButTheLocation() async throws {
        let shrunk = try #require(await optimize(Fixture.photoWebP, quality: .balanced, keepOther: true).data)

        #expect(!Fixture.hasLocation(shrunk))
        let exif = Self.properties(shrunk)[kCGImagePropertyExifDictionary] as? [CFString: Any]
        #expect(exif?[kCGImagePropertyExifLensModel] as? String == "Test lens")
    }

    /// `Fixture.photoWebP` with an XMP packet that has a keyword (Dublin Core's subject), which
    /// no EXIF tag holds, in an "XMP " chunk after the image data, flagged in the VP8X header.
    static let photoWithXMP: Data = {
        let xmp = Data(
            #"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">"#.utf8
        ) + Data(
            #"<rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/">"#.utf8
        ) + Data(#"<dc:subject><rdf:Bag><rdf:li>Test keyword</rdf:li></rdf:Bag></dc:subject>"#.utf8)
            + Data("</rdf:Description></rdf:RDF></x:xmpmeta>".utf8)
        func littleEndian(_ value: Int) -> Data { withUnsafeBytes(of: UInt32(value).littleEndian) { Data($0) } }
        var webp = Fixture.photoWebP
        webp += Data("XMP ".utf8) + littleEndian(xmp.count) + xmp + (xmp.count % 2 == 1 ? Data([0]) : Data())
        // The VP8X flags byte: XMP is 0x04.
        webp[webp.startIndex + 20] |= 0x04
        webp.replaceSubrange((webp.startIndex + 4)..<(webp.startIndex + 8), with: littleEndian(webp.count - 8))
        return webp
    }()

    /// The keyword in `image`'s XMP, as ImageIO reads it.
    static func keyword(_ image: Data) -> String? {
        let source = CGImageSourceCreateWithData(image as CFData, nil)!
        let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil)
        let tag = metadata.flatMap { CGImageMetadataCopyTagWithPath($0, nil, "dc:subject[0]" as CFString) }
        return tag.flatMap { CGImageMetadataTagCopyValue($0) as? String }
    }

    /// **Keep other metadata** keeps the XMP as it does for a JPEG, the location removed from it.
    @Test(arguments: [QualityPreset.lossless, .balanced])
    func keepOtherMetadataKeepsTheXMP(_ quality: QualityPreset) async throws {
        #expect(Self.keyword(Self.photoWithXMP) == "Test keyword")
        #expect(Fixture.hasLocation(Self.photoWithXMP))

        let kept = try #require(await optimize(Self.photoWithXMP, quality: quality, keepOther: true).data)
        #expect(Self.keyword(kept) == "Test keyword")
        #expect(!Fixture.hasLocation(kept))
        #expect(Self.shownSize(kept) == (192, 256))

        let removed = try #require(await optimize(Self.photoWithXMP, quality: quality).data)
        #expect(Self.keyword(removed) == nil)
    }

    @Test func withRemoveLocationOffTheLocationStays() async throws {
        let shrunk = try #require(await optimize(Fixture.photoWebP, quality: .balanced, removeLocation: false).data)

        #expect(Fixture.hasLocation(shrunk))
    }

    /// An animated WebP stays as it is ("Skipped: animated image"): Scrunch keeps no single frame.
    @Test func anAnimatedWebPStaysAsItIs() async {
        for quality in QualityPreset.allCases {
            let (data, reason, error) = await optimize(Fixture.animatedWebP, quality: quality)

            #expect(data == nil && error == nil)
            #expect(reason == UnchangedReason.animated.rawValue)
        }
    }

    /// A WebP has no fast lossless step: the first tier gives no result, and the final tier does
    /// the work.
    @Test func theFirstTierLeavesAWebPAsItIs() async {
        let (data, reason, error) = await heic.optimizeFast(Fixture.photoWebP)

        #expect(data == nil && error == nil)
        #expect(reason == UnchangedReason.alreadyOptimal.rawValue)
    }

    /// With another output format (#159), the engine's encoder for it makes the file, from the
    /// pixels the helper decoded: turned upright by the orientation, without the location.
    @Test(arguments: [ImageType.png, .jpeg, .avif])
    func aWebPConvertsToAnotherFormat(_ format: ImageType) async throws {
        let (data, reason, error) = await heic.convert(Fixture.photoWebP, to: format)

        let converted = try #require(data, "\(String(describing: reason)) \(String(describing: error))")
        #expect(HEICDecoderTests.type(converted) == format.rawValue)
        #expect(!Fixture.hasLocation(converted))
        #expect(Self.shownSize(converted) == (192, 256))
    }

    @Test func anAnimatedWebPIsNotConverted() async {
        let (data, reason, error) = await heic.convert(Fixture.animatedWebP, to: .png)

        #expect(data == nil && error == nil)
        #expect(reason == UnchangedReason.animated.rawValue)
    }

    @Test func aTruncatedWebPIsAnErrorNotACrash() async {
        let truncated = Fixture.photoWebP.prefix(Fixture.photoWebP.count / 2)

        #expect(await optimize(truncated, quality: .balanced).error != nil)
        #expect(await decode(truncated).error != nil)
    }

    /// The WebP files of the engine's fuzz corpus, as the helper reads them: every request
    /// answers, with an image, a reason or an error, and never crashes the helper.
    @Test func everyWebPInTheFuzzCorpusIsAnsweredWithoutACrash() async throws {
        let corpus = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../../engine/fuzz/corpus/untrusted_input").standardized
        let files = try FileManager.default.contentsOfDirectory(at: corpus, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "webp" }
        #expect(files.count >= 3)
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
