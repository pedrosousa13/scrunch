import CoreGraphics
import Foundation
import ImageIO
import ScrunchDecoderProtocol
import ScrunchDecoderService
import Testing
import UniformTypeIdentifiers

/// HEIC input (#161) in the decoder helper: decoded and encoded with ImageIO there, and only
/// there.
@Suite struct HEICDecoderTests {
    let service = DecoderService()

    /// The helper's `decode` reply: RGBA8 pixels and their size, or an error.
    func decode(_ image: Data) async -> (rgba: [UInt8], width: Int, height: Int, error: String?) {
        await withCheckedContinuation { done in
            service.decode(image) { rgba, width, height, error in
                done.resume(returning: (rgba.map { [UInt8]($0) } ?? [], width, height, error))
            }
        }
    }

    /// The RGBA8 pixel at `x`, `y` (from the top left).
    static func pixel(_ rgba: [UInt8], width: Int, _ x: Int, _ y: Int) -> [Int] {
        let start = (y * width + x) * 4
        return rgba[start..<start + 4].map(Int.init)
    }

    /// Whether every channel is within `tolerance` of `expected`.
    static func near(_ pixel: [Int], _ expected: [Int], tolerance: Int = 3) -> Bool {
        zip(pixel, expected).allSatisfy { abs($0 - $1) <= tolerance }
    }

    /// The helper's `optimize` reply, with no budget, as a file's shrink sends it: the image, the
    /// reason it stays, and the error.
    func optimize(
        _ image: Data, quality: QualityPreset, removeLocation: Bool = true, keepOther: Bool = false
    ) async -> (data: Data?, reason: String?, error: String?) {
        await withCheckedContinuation { done in
            DispatchQueue.global().async {
                service.optimize(
                    image, id: UUID(), quality: quality.rawValue, budgetMilliseconds: DecoderHelper.noBudget,
                    removeLocation: removeLocation, keepOtherMetadata: keepOther, shrinkHDR: true, pureRustPNG: false,
                    ownPNGQuantizer: false, pureRustJPEG: false
                ) { done.resume(returning: ($0, $2, $3)) }
            }
        }
    }

    /// The first image's properties, as ImageIO reads them.
    static func properties(_ image: Data) -> [CFString: Any] {
        let source = CGImageSourceCreateWithData(image as CFData, nil)!
        return CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as! [CFString: Any]
    }

    static func type(_ image: Data) -> String? {
        CGImageSourceCreateWithData(image as CFData, nil).flatMap(CGImageSourceGetType) as String?
    }

    /// The largest difference between two images' channels.
    static func largestDifference(_ a: [UInt8], _ b: [UInt8]) -> Int {
        zip(a, b).map { abs(Int($0) - Int($1)) }.max() ?? 0
    }

    /// At Lossless, a HEIC is not encoded again: ImageIO's HEVC encoder has no lossless mode, so
    /// only the metadata the policy removes goes, and every pixel stays as it was. The lossless
    /// bound is zero.
    @Test func atLosslessAHEICKeepsEveryPixelAndLosesItsLocation() async throws {
        let (data, reason, error) = await optimize(Fixture.photoHEIC, quality: .lossless)

        let shrunk = try #require(data)
        #expect(reason == nil && error == nil)
        #expect(shrunk.count < Fixture.photoHEIC.count)
        #expect(Self.type(shrunk) == "public.heic")
        let (before, after) = (await decode(Fixture.photoHEIC), await decode(shrunk))
        #expect((after.width, after.height) == (256, 192))
        #expect(Self.largestDifference(before.rgba, after.rgba) == 0)
        #expect(!Fixture.hasLocation(shrunk))
    }

    /// At Balanced and Smallest the engine's quality search picks the HEVC quality: smaller than
    /// the Lossless result, and still HEIC that looks the same.
    @Test(arguments: [QualityPreset.balanced, .smallest])
    func aLossyPresetEncodesTheHEICAgainSmaller(_ quality: QualityPreset) async throws {
        let lossless = try #require(await optimize(Fixture.photoHEIC, quality: .lossless).data)
        let shrunk = try #require(await optimize(Fixture.photoHEIC, quality: quality).data)

        #expect(shrunk.count < lossless.count)
        #expect(Self.type(shrunk) == "public.heic")
        let (before, after) = (await decode(Fixture.photoHEIC), await decode(shrunk))
        #expect((after.width, after.height) == (256, 192))
        #expect(Self.near(Self.pixel(after.rgba, width: 256, 128, 96), Self.pixel(before.rgba, width: 256, 128, 96), tolerance: 12))
    }

    @Test(arguments: [QualityPreset.lossless, .balanced, .smallest])
    func theColorProfileAndOrientationAreKept(_ quality: QualityPreset) async throws {
        let shrunk = try #require(await optimize(Fixture.photoHEIC, quality: quality).data)

        let properties = Self.properties(shrunk)
        #expect(properties[kCGImagePropertyOrientation] as? Int == 6)
        #expect(properties[kCGImagePropertyProfileName] as? String == "Display P3")
    }

    @Test(arguments: [QualityPreset.lossless, .balanced])
    func removeLocationRemovesTheGPSDataAndOtherMetadataGoesByDefault(_ quality: QualityPreset) async throws {
        let shrunk = try #require(await optimize(Fixture.photoHEIC, quality: quality).data)

        #expect(!Fixture.hasLocation(shrunk))
        #expect((Self.properties(shrunk)[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifLensModel] == nil)
    }

    @Test func keepOtherMetadataKeepsAllButTheLocation() async throws {
        let shrunk = try #require(await optimize(Fixture.photoHEIC, quality: .balanced, keepOther: true).data)

        #expect(!Fixture.hasLocation(shrunk))
        let exif = Self.properties(shrunk)[kCGImagePropertyExifDictionary] as? [CFString: Any]
        #expect(exif?[kCGImagePropertyExifLensModel] as? String == "Test lens")
    }

    @Test func withRemoveLocationOffTheLocationStays() async throws {
        let shrunk = try #require(await optimize(Fixture.photoHEIC, quality: .balanced, removeLocation: false).data)

        #expect(Fixture.hasLocation(shrunk))
    }

    /// An HDR HEIC stays as it is ("Skipped: HDR image"): encoding it again would flatten it.
    @Test(arguments: [Fixture.isoGainMapHEIC, Fixture.pqHEIC])
    func anHDRHEICStaysAsItIs(_ image: Data) async {
        for quality in QualityPreset.allCases {
            let (data, reason, error) = await optimize(image, quality: quality)

            #expect(data == nil && error == nil)
            #expect(reason == UnchangedReason.hdr.rawValue)
        }
    }

    /// An animated HEIC stays as it is ("Skipped: animated image"): Scrunch keeps no single frame.
    @Test func anAnimatedHEICStaysAsItIs() async {
        let (data, reason, error) = await optimize(Fixture.animatedHEIC, quality: .balanced)

        #expect(data == nil && error == nil)
        #expect(reason == UnchangedReason.animated.rawValue)
    }

    @Test func aTruncatedHEICIsAnErrorNotACrash() async {
        let truncated = Fixture.photoHEIC.prefix(Fixture.photoHEIC.count / 2)

        #expect(await optimize(truncated, quality: .balanced).error != nil)
        #expect(await decode(truncated).error != nil)
    }

    @Test func aHEICDecodesToItsStoredSizeAndColors() async throws {
        let decoded = await decode(Fixture.photoHEIC)

        #expect(decoded.error == nil)
        // The stored pixels, not turned by the orientation, as for PNG and JPEG.
        #expect((decoded.width, decoded.height) == (256, 192))
        #expect(decoded.rgba.count == 256 * 192 * 4)
        // In the image's own color space, Display P3, as the engine decodes PNG and JPEG.
        #expect(Self.near(Self.pixel(decoded.rgba, width: 256, 8, 8), [191, 64, 64, 255]))
        #expect(Self.near(Self.pixel(decoded.rgba, width: 256, 247, 8), [64, 64, 191, 255]))
    }
}
