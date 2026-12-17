import CoreGraphics
import Foundation
import ImageIO
import ScrunchDecoderProtocol
import ScrunchDecoderService
import Testing
import UniformTypeIdentifiers

/// HEIC input (#161) in the decoder helper: decoded and encoded with ImageIO there, and only
/// there.
@Suite(.hardwareEncoder) struct HEICDecoderTests {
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
                    removeLocation: removeLocation, keepOtherMetadata: keepOther, encoders: EncoderSwitches().bitmask
                ) { done.resume(returning: ($0, $3, $4)) }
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

    /// The helper's `optimizeFast` reply, as the first tier sends it: the image, the reason it
    /// stays, and the error.
    func optimizeFast(_ image: Data) async -> (data: Data?, reason: String?, error: String?) {
        await withCheckedContinuation { done in
            service.optimizeFast(image, removeLocation: true, keepOtherMetadata: false, encoders: EncoderSwitches().bitmask) {
                done.resume(returning: ($0, $3, $4))
            }
        }
    }

    /// The first tier's fast lossless step for a HEIC (ADR-0002): its metadata rewritten, the
    /// location gone, every pixel kept.
    @Test func theFirstTierRemovesTheLocationAndKeepsEveryPixel() async throws {
        let (data, reason, error) = await optimizeFast(Fixture.photoHEIC)

        let shrunk = try #require(data)
        #expect(reason == nil && error == nil)
        #expect(Self.type(shrunk) == "public.heic")
        #expect(!Fixture.hasLocation(shrunk))
        let (before, after) = (await decode(Fixture.photoHEIC), await decode(shrunk))
        #expect(Self.largestDifference(before.rgba, after.rgba) == 0)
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

    /// A grayscale HEIC keeps its gray color profile, and decodes to the same grays: the quality
    /// search scores the input and every candidate after the same conversion to RGB, so the score
    /// matches what the output shows. (At Lossless it has no metadata to remove, so it stays.)
    @Test(arguments: [QualityPreset.balanced, .smallest])
    func aGrayHEICKeepsItsProfileAndItsGrays(_ quality: QualityPreset) async throws {
        let gray = try await Fixture.grayHEIC
        let source = Self.properties(gray)
        #expect(source[kCGImagePropertyColorModel] as? String == "Gray")

        let (data, reason, error) = await optimize(gray, quality: quality)

        let shrunk = try #require(data, "\(String(describing: reason)) \(String(describing: error))")
        let properties = Self.properties(shrunk)
        #expect(properties[kCGImagePropertyColorModel] as? String == "Gray")
        #expect(properties[kCGImagePropertyProfileName] as? String == source[kCGImagePropertyProfileName] as? String)
        let (before, after) = (await decode(gray), await decode(shrunk))
        #expect(after.error == nil)
        #expect((after.width, after.height) == (256, 192))
        let middle = Self.pixel(after.rgba, width: 256, 128, 96)
        #expect(Self.near(middle, Self.pixel(before.rgba, width: 256, 128, 96), tolerance: 6))
        #expect(middle[0] == middle[1] && middle[1] == middle[2], "\(middle)")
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

    /// A location nested in XMP structures goes too, at every preset, while the rest of the
    /// metadata stays: Remove location strips GPS wherever it is.
    @Test(arguments: [QualityPreset.lossless, .balanced, .smallest])
    func removeLocationRemovesGPSNestedInXMP(_ quality: QualityPreset) async throws {
        let nested = try await Fixture.nestedLocationHEIC
        #expect(Fixture.locationTags(nested).count >= 2)

        let shrunk = try #require(await optimize(nested, quality: quality, keepOther: true).data)

        #expect(Fixture.locationTags(shrunk) == [])
        #expect(!Fixture.hasLocation(shrunk))
        let source = try #require(CGImageSourceCreateWithData(shrunk as CFData, nil))
        let metadata = try #require(CGImageSourceCopyMetadataAtIndex(source, 0, nil))
        let city = CGImageMetadataCopyStringValueWithPath(metadata, nil, "Iptc4xmpExt:LocationCreated.Iptc4xmpExt:City" as CFString)
        #expect(city as String? == "Lisbon")
        let exif = Self.properties(shrunk)[kCGImagePropertyExifDictionary] as? [CFString: Any]
        #expect(exif?[kCGImagePropertyExifLensModel] as? String == "Test lens")
    }

    @Test func withRemoveLocationOffTheLocationStays() async throws {
        let shrunk = try #require(await optimize(Fixture.photoHEIC, quality: .balanced, removeLocation: false).data)

        #expect(Fixture.hasLocation(shrunk))
    }

    /// The helper's `convert` reply with no budget, as a file's output format (#159) sends it:
    /// the image, the reason it stays, and the error.
    func convert(_ image: Data, to format: ImageType, quality: QualityPreset = .balanced) async
        -> (data: Data?, reason: String?, error: String?)
    {
        await withCheckedContinuation { done in
            DispatchQueue.global().async {
                service.convert(
                    image, id: UUID(), format: format.rawValue, quality: quality.rawValue, budgetMilliseconds: DecoderHelper.noBudget,
                    removeLocation: true, keepOtherMetadata: false, encoders: EncoderSwitches().bitmask
                ) { done.resume(returning: ($0, $1, $2)) }
            }
        }
    }

    /// With another output format (#159), the engine's encoder for it makes the file, from the
    /// pixels the helper decoded: turned upright by the orientation, without the location.
    @Test(arguments: [ImageType.webp, .png, .jpeg, .avif])
    func aHEICConvertsToAnotherFormat(_ format: ImageType) async throws {
        let (data, reason, error) = await convert(Fixture.photoHEIC, to: format)

        let converted = try #require(data)
        #expect(reason == nil && error == nil)
        #expect(Self.type(converted) == format.rawValue)
        #expect(!Fixture.hasLocation(converted))
        // Orientation 6 shows the 256 × 192 stored image as 192 × 256: the engine keeps the
        // orientation where the format has EXIF, and else turns the pixels upright.
        let properties = Self.properties(converted)
        let (width, height) = (properties[kCGImagePropertyPixelWidth] as? Int ?? 0, properties[kCGImagePropertyPixelHeight] as? Int ?? 0)
        let turned = (5...8).contains(properties[kCGImagePropertyOrientation] as? Int ?? 1)
        #expect(turned ? (height, width) == (192, 256) : (width, height) == (192, 256))
    }

    /// An HDR HEIC is not converted and flattened: it stays as it is, as for its own format.
    @Test(arguments: [try await Fixture.isoGainMapHEIC, try await Fixture.pqHEIC])
    func anHDRHEICIsNotConverted(_ image: Data) async {
        let (data, reason, error) = await convert(image, to: .webp)

        #expect(data == nil && error == nil)
        #expect(reason == UnchangedReason.hdr.rawValue)
    }

    @Test func anAnimatedHEICIsNotConverted() async throws {
        let (data, reason, error) = await convert(try await Fixture.animatedHEIC, to: .webp)

        #expect(data == nil && error == nil)
        #expect(reason == UnchangedReason.animated.rawValue)
    }

    /// An HDR HEIC stays as it is ("Skipped: HDR image"): encoding it again would flatten it.
    @Test(arguments: [try await Fixture.isoGainMapHEIC, try await Fixture.pqHEIC])
    func anHDRHEICStaysAsItIs(_ image: Data) async {
        for quality in QualityPreset.allCases {
            let (data, reason, error) = await optimize(image, quality: quality)

            #expect(data == nil && error == nil)
            #expect(reason == UnchangedReason.hdr.rawValue)
        }
    }

    /// An animated HEIC stays as it is ("Skipped: animated image"): Scrunch keeps no single frame.
    @Test func anAnimatedHEICStaysAsItIs() async throws {
        let (data, reason, error) = await optimize(try await Fixture.animatedHEIC, quality: .balanced)

        #expect(data == nil && error == nil)
        #expect(reason == UnchangedReason.animated.rawValue)
    }

    @Test func aTruncatedHEICIsAnErrorNotACrash() async {
        let truncated = Fixture.photoHEIC.prefix(Fixture.photoHEIC.count / 2)

        #expect(await optimize(truncated, quality: .balanced).error != nil)
        #expect(await decode(truncated).error != nil)
    }

    /// The HEIC files of the engine's fuzz corpus, as the helper reads them: every request
    /// answers, with an image, a reason or an error, and never crashes the helper.
    @Test func everyHEICInTheFuzzCorpusIsAnsweredWithoutACrash() async throws {
        let corpus = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../../engine/fuzz/corpus/untrusted_input").standardized
        let files = try FileManager.default.contentsOfDirectory(at: corpus, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "heic" }
        #expect(files.count >= 2)
        for file in files {
            let image = try Data(contentsOf: file)
            for quality in QualityPreset.allCases {
                let (data, reason, error) = await optimize(image, quality: quality)
                #expect((data != nil) != (reason != nil || error != nil), "\(file.lastPathComponent)")
            }
            let (data, reason, error) = await convert(image, to: .webp)
            #expect((data != nil) != (reason != nil || error != nil), "\(file.lastPathComponent)")
            _ = await decode(image)
        }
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

/// The HEIC budget that depends on the machine's speed (ADR-0001's 2026-12-07 amendment,
/// ADR-0002): the first tier's fast lossless step on a 12 MP HEIC within 150 ms. A suite whose
/// name ends in `TimingTests` runs only in scripts/test.sh's Timing step.
@Suite(.hardwareEncoder) struct HEICTimingTests {
    /// The 12 MP photo fixture (4032x3024, Display P3) saved as HEIC by ImageIO, with a GPS
    /// location for the first tier to remove. Encoded on first use, under the hardware encoder's
    /// lock.
    static var photo12MP: Data { get async throws { try await HardwareEncoderLock.get(madePhoto12MP) } }
    private static let madePhoto12MP = Fixture.make("photo12MP") {
        let jpeg = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../../engine/tests/fixtures/photo-12mp.jpg").standardized
        return try Fixture.withLocation(Data(contentsOf: jpeg), as: .heic)
    }

    @Test func theFirstTierOfA12MPHEICTakesUnder150ms() async throws {
        let service = DecoderService()
        let tests = HEICDecoderTests()
        let photo12MP = try await Self.photo12MP
        #expect(HEICDecoderTests.type(photo12MP) == "public.heic")
        #expect(HEICDecoderTests.properties(photo12MP)[kCGImagePropertyPixelWidth] as? Int == 4032)
        #expect(Fixture.hasLocation(photo12MP))
        // Once to warm ImageIO up, as a helper that already answered a request is.
        _ = await tests.optimizeFast(photo12MP)

        let start = ContinuousClock.now
        let (data, _, error) = await withCheckedContinuation { done in
            service.optimizeFast(photo12MP, removeLocation: true, keepOtherMetadata: false, encoders: EncoderSwitches().bitmask) {
                done.resume(returning: ($0, $3, $4))
            }
        }
        let elapsed = ContinuousClock.now - start

        #expect(error == nil)
        let shrunk = try #require(data)
        #expect(!Fixture.hasLocation(shrunk))
        #expect(elapsed < .milliseconds(150), "\(elapsed)")
    }
}
