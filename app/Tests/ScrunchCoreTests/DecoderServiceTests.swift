import Foundation
import ImageIO
import ScrunchDecoderProtocol
import ScrunchDecoderService
import ScrunchEngine
import Synchronization
import Testing

@Suite struct DecoderServiceTests {
    final class Overruns: Sendable {
        let count = Mutex(0)
        func record() { count.withLock { $0 += 1 } }
        var value: Int { count.withLock { $0 } }
    }

    /// Runs `optimize` on `service` with `budget`, 1 s unless given; nil for no budget (#172).
    /// Returns its reply.
    static func optimize(
        _ image: Data, id: UUID = UUID(), quality: QualityPreset = .smallest,
        budget: Duration? = DecoderHelper.optimizerBudget, on service: DecoderService
    ) async -> (Data?, String?, String?) {
        let budget = budget.map { Int($0 / .milliseconds(1)) } ?? DecoderHelper.noBudget
        return await optimize(image, id: id, quality: quality, budgetMilliseconds: budget, on: service)
    }

    /// Runs `optimize` on `service` with `budgetMilliseconds` as sent over XPC. Returns its reply.
    static func optimize(
        _ image: Data, id: UUID = UUID(), quality: QualityPreset = .smallest, budgetMilliseconds budget: Int,
        on service: DecoderService
    ) async -> (Data?, String?, String?) {
        await withCheckedContinuation { done in
            DispatchQueue.global().async {
                service.optimize(
                    image, id: id, quality: quality.rawValue, budgetMilliseconds: budget,
                    removeLocation: true, keepOtherMetadata: false, encoders: EncoderSwitches().bitmask
                ) {
                    done.resume(returning: ($0, $3, $4))
                }
            }
        }
    }

    /// Runs `convert` of `image` to PNG on `service` with `budget` (#207). Returns its reply.
    static func convert(_ image: Data, budget: Duration, on service: DecoderService) async -> (Data?, String?, String?) {
        await withCheckedContinuation { done in
            DispatchQueue.global().async {
                service.convert(
                    image, id: UUID(), format: ImageType.png.rawValue, quality: QualityPreset.balanced.rawValue,
                    budgetMilliseconds: Int(budget / .milliseconds(1)), removeLocation: true, keepOtherMetadata: false,
                    encoders: EncoderSwitches().bitmask
                ) { done.resume(returning: ($0, $1, $2)) }
            }
        }
    }

    /// Runs `fitUnder` (#121) on `service`, in `format`, by default the image's own. Returns its
    /// reply: the image, whether it was downscaled, the reason and the error.
    static func fit(
        _ image: Data, under maxBytes: Int, as format: ImageType? = nil, on service: DecoderService
    ) async -> (Data?, Bool, String?, String?) {
        let format = format ?? ImageType(signatureOf: image)
        return await withCheckedContinuation { done in
            DispatchQueue.global().async {
                service.fitUnder(
                    image, id: UUID(), maxBytes: maxBytes, format: format?.rawValue ?? "", quality: QualityPreset.balanced.rawValue,
                    removeLocation: true, keepOtherMetadata: false, encoders: EncoderSwitches().bitmask
                ) {
                    done.resume(returning: ($0, $1, $2, $3))
                }
            }
        }
    }

    /// Runs `downscale` on a new service at the Balanced preset, cropped to `crop` (x, y, width,
    /// height) when given, with its longest side at most `longestSide` (#119) when not 0. Returns
    /// its reply, without the transparency.
    static func downscale(
        _ image: Data, crop: (Int, Int, Int, Int) = (0, 0, 0, 0), percent: Int, longestSide: Int = 0
    ) async -> (Data?, Int, Int, String?) {
        await withCheckedContinuation { done in
            DispatchQueue.global().async {
                DecoderService().downscale(
                    image, cropX: crop.0, cropY: crop.1, cropWidth: crop.2, cropHeight: crop.3, percent: percent,
                    longestSide: longestSide, quality: QualityPreset.balanced.rawValue,
                    budgetMilliseconds: DecoderHelper.noBudget, removeLocation: true,
                    keepOtherMetadata: false, encoders: EncoderSwitches().bitmask
                ) { data, width, height, _, error in done.resume(returning: (data, width, height, error)) }
            }
        }
    }

    /// Runs `shownSize` on a new service. Returns its reply.
    static func shownSize(_ image: Data) async -> (Int, Int, String?) {
        await withCheckedContinuation { done in
            DispatchQueue.global().async {
                DecoderService().shownSize(image) { done.resume(returning: ($0, $1, $2)) }
            }
        }
    }

    /// Fit under (#121) carries the limit to the engine and its outcome back: the fitted JPEG,
    /// or why the image stays. A JPEG already under the limit still gets the preset's shrink.
    @Test func fitUnderRepliesWithTheFittedImageOrWhyItStays() async {
        let service = DecoderService()
        let limit = Fixture.photoJPEG.count / 2

        let (fitted, _, noReason, noError) = await Self.fit(Fixture.photoJPEG, under: limit, on: service)
        let (underLimit, _, _, _) = await Self.fit(Fixture.photoJPEG, under: Fixture.photoJPEG.count, on: service)
        let (none, _, doesNotFit, _) = await Self.fit(Fixture.photoJPEG, under: 100, on: service)

        #expect(fitted.map { $0.count <= limit } == true)
        #expect(noReason == nil && noError == nil)
        #expect(underLimit.map { $0.count < Fixture.photoJPEG.count } == true)
        #expect(none == nil && doesNotFit == FitReason.doesNotFit.rawValue)
    }

    /// Fit under (#121) fits a HEIC, a WebP, an AVIF and a TIFF in its own format too, at or
    /// under the limit. A limit nothing reaches leaves the image as it is; one it is already
    /// under gives the preset's shrink, or changes nothing when the preset finds nothing smaller.
    @Test(.hardwareEncoder, arguments: [ImageType.heic, .webp, .avif, .tiff])
    func fitUnderFitsEveryFormatInItsOwnFormat(_ type: ImageType) async throws {
        let service = DecoderService()
        let input = Self.photo(type)
        let limit = input.count / 3

        let (data, _, reason, error) = await Self.fit(input, under: limit, on: service)
        let (none, _, doesNotFit, _) = await Self.fit(input, under: 100, on: service)
        let (underData, _, under, _) = await Self.fit(input, under: input.count, on: service)

        let image = try #require(data, "\(reason ?? error ?? "no reason")")
        #expect(HEICDecoderTests.type(image) == type.rawValue)
        #expect(image.count <= limit, "\(image.count) for \(limit)")
        #expect(!Fixture.hasLocation(image))
        #expect(none == nil && doesNotFit == FitReason.doesNotFit.rawValue)
        #expect(underData.map { $0.count < input.count } ?? (under == FitReason.underLimit.rawValue))
    }

    /// Quality first, then size (#121): a lossless WebP fits a third of its size at a lower
    /// quality, at its full size. A TIFF is lossless at every preset, so only a smaller size
    /// fits it.
    @Test func fitUnderLowersTheQualityFirstAndDownscalesOnlyWhenThatIsNotEnough() async throws {
        let service = DecoderService()

        let (webP, webPDownscaled, _, webPError) = await Self.fit(Fixture.photoWebP, under: Fixture.photoWebP.count / 3, on: service)
        let (tiff, tiffDownscaled, _, tiffError) = await Self.fit(Fixture.photoTIFF, under: Fixture.photoTIFF.count / 3, on: service)

        let webPImage = try #require(webP, "\(webPError ?? "no error")")
        #expect(!webPDownscaled)
        #expect(WebPDecoderTests.shownSize(webPImage) == WebPDecoderTests.shownSize(Fixture.photoWebP))
        let tiffImage = try #require(tiff, "\(tiffError ?? "no error")")
        #expect(tiffDownscaled)
        let (width, height) = WebPDecoderTests.shownSize(tiffImage)
        let (fullWidth, fullHeight) = WebPDecoderTests.shownSize(Fixture.photoTIFF)
        #expect(width < fullWidth && height < fullHeight)
    }

    /// An image already under the limit still gets the preset's own shrink, as the run that
    /// shrank it did (#121): a lossless WebP comes back smaller, at its full size.
    @Test func fitUnderGivesAnImageAlreadyUnderTheLimitThePresetsShrink() async throws {
        let (data, downscaled, reason, error) = await Self.fit(Fixture.photoWebP, under: Fixture.photoWebP.count, on: DecoderService())

        let image = try #require(data, "\(reason ?? error ?? "no reason")")
        #expect(image.count < Fixture.photoWebP.count)
        #expect(!downscaled)
        #expect(WebPDecoderTests.shownSize(image) == WebPDecoderTests.shownSize(Fixture.photoWebP))
    }

    /// An HDR HEIC keeps its quality and size, to stay HDR: nothing fits.
    @Test func fitUnderDoesNotFitAnHDRHEIC() async throws {
        let pq = try await Fixture.pqHEIC
        let (data, _, reason, _) = await Self.fit(pq, under: pq.count / 2, on: DecoderService())

        #expect(data == nil)
        #expect(reason == FitReason.doesNotFit.rawValue)
    }

    private static func photo(_ type: ImageType) -> Data {
        switch type {
        case .heic: Fixture.photoHEIC
        case .webp: Fixture.photoWebP
        case .avif: Fixture.photoAVIF
        default: Fixture.photoTIFF
        }
    }

    /// The capsule's minus button (#116) goes through the helper: a 64 × 64 PNG at 50% comes back
    /// as a 32 × 32 PNG.
    @Test func downscaleRepliesWithTheImageAtThatShareOfItsSize() async throws {
        let (data, width, height, error) = await Self.downscale(Fixture.compressible, percent: 50)

        let image = try #require(data, "\(error ?? "no error")")
        #expect(image.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        #expect(width == 32 && height == 32)
    }

    /// Every format the helper shrinks in its own format is downscaled in it too (#116): the
    /// fixtures are 256 × 192 with orientation 6, in Display P3. At 50% each shows 96 × 128, as
    /// the reply says, and keeps its profile: the red square shows in the same color, which it
    /// would not as sRGB. A HEIC and a TIFF keep the orientation tag; a WebP and an AVIF are
    /// turned upright, as when they are shrunk.
    @Test(.hardwareEncoder, arguments: [ImageType.heic, .webp, .avif, .tiff])
    func downscaleKeepsTheFormatProfileAndOrientation(_ type: ImageType) async throws {
        let (input, redShown): (Data, (Int, Int)) = switch type {
        case .heic: (Fixture.photoHEIC, (4, 4))
        case .tiff: (Fixture.photoTIFF, (4, 4))
        case .webp: (Fixture.photoWebP, (91, 4))
        default: (Fixture.photoAVIF, (91, 4))
        }

        let (data, width, height, error) = await Self.downscale(input, percent: 50)

        let image = try #require(data, "\(error ?? "no error")")
        #expect(HEICDecoderTests.type(image) == type.rawValue)
        #expect((width, height) == (96, 128))
        #expect(WebPDecoderTests.shownSize(image) == (96, 128))
        // As the WebP and AVIF shrink tests check: a profile, and the red square shows it is the
        // image's.
        #expect((HEICDecoderTests.properties(image)[kCGImagePropertyProfileName] as? String) != nil)
        let red = WebPDecoderTests.shownInSRGB(input, 8, 8)
        let shown = WebPDecoderTests.shownInSRGB(image, redShown.0, redShown.1)
        #expect(HEICDecoderTests.near(shown, red, tolerance: 10), "\(shown) for \(red)")
        #expect(!Fixture.hasLocation(image))
    }

    /// Maximum size (#119) goes through the helper, for the engine's formats and ImageIO's: the
    /// fixtures show at 64 × 64 (the PNG) and 192 × 256 (the HEIC and the TIFF, stored sideways),
    /// and each comes back with its longest side at 48, the other in proportion.
    @Test(.hardwareEncoder, arguments: [ImageType.png, .heic, .tiff])
    func downscaleCapsTheLongestSide(_ type: ImageType) async throws {
        let (input, shown): (Data, (Int, Int)) = switch type {
        case .png: (Fixture.compressible, (48, 48))
        case .heic: (Fixture.photoHEIC, (36, 48))
        default: (Fixture.photoTIFF, (36, 48))
        }

        let (data, width, height, error) = await Self.downscale(input, percent: 100, longestSide: 48)

        let image = try #require(data, "\(error ?? "no error")")
        #expect(HEICDecoderTests.type(image) == type.rawValue)
        #expect((width, height) == shown)
        #expect(WebPDecoderTests.shownSize(image) == shown)
    }

    /// A gray HEIC stays gray, in its own profile; a 16-bit TIFF comes out 8-bit, as a 16-bit
    /// PNG does.
    @Test(.hardwareEncoder) func aGrayHEICAndA16BitTIFFAreDownscaledInTheirFormat() async throws {
        let (gray, _, _, grayError) = await Self.downscale(try await Fixture.grayHEIC, percent: 50)
        let (tiff, width, _, tiffError) = await Self.downscale(Fixture.photo16BitTIFF, percent: 50)

        let grayImage = try #require(gray, "\(grayError ?? "no error")")
        #expect(HEICDecoderTests.type(grayImage) == ImageType.heic.rawValue)
        #expect(HEICDecoderTests.properties(grayImage)[kCGImagePropertyColorModel] as? String == "Gray")
        let tiffImage = try #require(tiff, "\(tiffError ?? "no error")")
        #expect(HEICDecoderTests.type(tiffImage) == ImageType.tiff.rawValue)
        #expect(width == 64)
        #expect(HEICDecoderTests.properties(tiffImage)[kCGImagePropertyDepth] as? Int == 8)
    }

    /// The Crop menu (#118) goes through the helper, for the formats the engine crops: a 64 × 64
    /// PNG cropped to its 32 × 32 top left, at 50%, comes back 16 × 16.
    @Test func downscaleCropsAPNG() async throws {
        let (shownWidth, shownHeight, sizeError) = await Self.shownSize(Fixture.compressible)
        let (data, width, height, error) = await Self.downscale(Fixture.compressible, crop: (0, 0, 32, 32), percent: 50)

        #expect(sizeError == nil && (shownWidth, shownHeight) == (64, 64))
        let image = try #require(data, "\(error ?? "no error")")
        #expect(image.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        #expect((width, height) == (16, 16))
    }

    /// And for the formats ImageIO reads. The fixtures are 256 × 192 with orientation 6, so they
    /// show 192 × 256, and the crop is in that size. The stored red square at 8, 8 shows at the
    /// top right: a 1:1 crop of the top right keeps it, and at 50% the crop shows 64 × 64, the
    /// square where the downscale test finds it in its format.
    @Test(.hardwareEncoder, arguments: [ImageType.heic, .webp, .avif, .tiff])
    func downscaleCropsTheImageAsItShows(_ type: ImageType) async throws {
        let input = Self.photo(type)
        let redShown = type == .heic || type == .tiff ? (4, 4) : (59, 4)

        let (shownWidth, shownHeight, sizeError) = await Self.shownSize(input)
        let (data, width, height, error) = await Self.downscale(input, crop: (64, 0, 128, 128), percent: 50)

        #expect(sizeError == nil && (shownWidth, shownHeight) == (192, 256))
        let image = try #require(data, "\(error ?? "no error")")
        #expect(HEICDecoderTests.type(image) == type.rawValue)
        #expect((width, height) == (64, 64))
        #expect(WebPDecoderTests.shownSize(image) == (64, 64))
        let red = WebPDecoderTests.shownInSRGB(input, 8, 8)
        let shown = WebPDecoderTests.shownInSRGB(image, redShown.0, redShown.1)
        #expect(HEICDecoderTests.near(shown, red, tolerance: 10), "\(shown) for \(red)")
    }

    /// As the engine's test of a crop of an image stored sideways: a TIFF stored 40 × 20 with
    /// orientation 8 (a quarter turn counterclockwise) shows 20 × 40, and each pixel's color says
    /// where it is stored. The crop keeps the pixels the upright image shows in it, as ImageIO
    /// turns the image upright, and the orientation stays.
    @Test func downscaleCropsAnImageStoredSidewaysInTheUprightImage() async throws {
        let (width, height) = (40, 20)
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let bytes = try #require(context.data).bindMemory(to: UInt8.self, capacity: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                (bytes[i], bytes[i + 1], bytes[i + 2], bytes[i + 3]) = (UInt8(x * 6), UInt8(y * 12), 0, 255)
            }
        }
        let output = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(output, ImageType.tiff.rawValue as CFString, 1, nil))
        let properties = [kCGImagePropertyOrientation: 8] as CFDictionary
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), properties)
        #expect(CGImageDestinationFinalize(destination))
        let input = output as Data

        // As it shows: 10 across, 20 down, from 5 across and 10 down.
        let (data, croppedWidth, croppedHeight, error) = await Self.downscale(input, crop: (5, 10, 10, 20), percent: 100)

        let image = try #require(data, "\(error ?? "no error")")
        #expect((croppedWidth, croppedHeight) == (10, 20))
        #expect(HEICDecoderTests.properties(image)[kCGImagePropertyOrientation] as? Int == 8)
        let (before, after) = (try Self.upright(input), try Self.upright(image))
        #expect((before.width, before.height) == (20, 40))
        #expect((after.width, after.height) == (10, 20))
        for y in 0..<20 {
            for x in 0..<10 {
                let shown = HEICDecoderTests.pixel(after.rgba, width: 10, x, y)
                let expected = HEICDecoderTests.pixel(before.rgba, width: 20, x + 5, y + 10)
                #expect(HEICDecoderTests.near(shown, expected), "pixel \(x), \(y): \(shown) for \(expected)")
            }
        }
    }

    /// `image` turned upright by its orientation, as ImageIO shows it, in sRGB RGBA.
    private static func upright(_ image: Data) throws -> (rgba: [UInt8], width: Int, height: Int) {
        let source = try #require(CGImageSourceCreateWithData(image as CFData, nil))
        let (shownWidth, shownHeight) = WebPDecoderTests.shownSize(image)
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(shownWidth, shownHeight),
        ] as CFDictionary
        let turned = try #require(CGImageSourceCreateThumbnailAtIndex(source, 0, options))
        let (width, height) = (turned.width, turned.height)
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(turned, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = UnsafeBufferPointer(start: try #require(context.data).assumingMemoryBound(to: UInt8.self), count: width * height * 4)
        return (Array(pixels), width, height)
    }

    /// A crop that is not inside the image, as it shows, is refused.
    @Test func downscaleRefusesACropOutsideTheImage() async {
        let (data, _, _, error) = await Self.downscale(Fixture.photoHEIC, crop: (0, 0, 256, 192), percent: 100)
        let (png, _, _, pngError) = await Self.downscale(Fixture.compressible, crop: (32, 0, 64, 64), percent: 100)

        #expect(data == nil)
        #expect(error == "cannot downscale: the crop is not inside the image")
        #expect(png == nil)
        #expect(pngError == "cannot downscale: the crop is not inside the image")
    }

    /// An HDR HEIC is refused, not flattened, as a PNG or JPEG one is.
    @Test func downscaleRefusesAnHDRHEIC() async throws {
        let (data, _, _, error) = await Self.downscale(try await Fixture.pqHEIC, percent: 50)

        #expect(data == nil)
        #expect(error == "cannot downscale: it is an HDR image")
    }

    /// Far longer than any delay before a cancel, as in the engine's cancel.rs: a search with
    /// this budget is still running when the cancel lands, however busy the machine.
    static let longBudget: Duration = .seconds(10)

    /// A service that gives a search up to `longBudget`, with a watchdog that allows for it.
    static func longSearches() -> DecoderService {
        DecoderService(watchdog: .seconds(30), budgetLimit: longBudget)
    }

    /// Cancels a search in flight on `service`, with `budget`. Returns how long the cancelled
    /// search took.
    static func cancelASearchInFlight(
        on service: DecoderService = DecoderService(), budget: Duration = DecoderHelper.optimizerBudget
    ) async throws -> Duration {
        let start = ContinuousClock.now
        let id = UUID()
        let screenshot = try Fixture.screenshot
        async let search = Self.optimize(screenshot, id: id, budget: budget, on: service)
        try await Task.sleep(for: .milliseconds(100))

        await Self.cancel(id, on: service)
        let (data, reason, error) = await search
        let elapsed = ContinuousClock.now - start

        #expect(data == nil && error == nil)
        #expect(reason == UnchangedReason.outOfTime.rawValue)
        return elapsed
    }

    @Test func cancelOptimizeEndsTheSearchInFlightOutOfTime() async throws {
        _ = try await Self.cancelASearchInFlight(on: Self.longSearches(), budget: Self.longBudget)
    }

    static func cancel(_ id: UUID, on service: DecoderService) async {
        await withCheckedContinuation { done in service.cancelOptimize(id: id) { done.resume() } }
    }

    /// `cancelOptimize` ends a conversion too (#207): a long one, as a large image to AVIF with
    /// no budget, replies at once with no image, while the engine's conversion still runs.
    @Test func cancelOptimizeEndsAConversionInFlightWithNoImage() async {
        let (entered, release) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
        let running = Mutex(false)
        // Holds the conversion in the engine until the test lets it go, or a hang guard.
        let service = DecoderService(watchdog: InProcessHelper.hangGuard, conversion: { input, _, _ in
            running.withLock { $0 = true }
            entered.signal()
            _ = release.wait(timeout: .now() + .seconds(30))
            running.withLock { $0 = false }
            return input
        })
        let id = UUID()
        async let conversion = withCheckedContinuation { done in
            DispatchQueue.global().async {
                service.convert(
                    Fixture.compressible, id: id, format: ImageType.avif.rawValue, quality: QualityPreset.balanced.rawValue,
                    budgetMilliseconds: DecoderHelper.noBudget, removeLocation: true, keepOtherMetadata: false,
                    encoders: EncoderSwitches().bitmask
                ) { data, reason, error in done.resume(returning: (data, reason, error, running.withLock { $0 })) }
            }
        }
        await withCheckedContinuation { done in DispatchQueue.global().async { entered.wait(); done.resume() } }

        await Self.cancel(id, on: service)
        let (data, reason, error, stillRunning) = await conversion
        release.signal()

        #expect(data == nil && error == nil)
        #expect(reason == UnchangedReason.outOfTime.rawValue)
        #expect(stillRunning)
    }

    /// The cancel can reach the helper before its search, on its own connection (#42).
    /// Cancels a search before it arrives. Returns how long the search took.
    static func cancelASearchBeforeItArrives() async throws -> Duration {
        let service = DecoderService()
        let id = UUID()
        let image = try Fixture.screenshot
        await Self.cancel(id, on: service)

        let start = ContinuousClock.now
        let (data, reason, error) = await Self.optimize(image, id: id, on: service)
        let elapsed = ContinuousClock.now - start

        #expect(data == nil && error == nil)
        #expect(reason == UnchangedReason.outOfTime.rawValue)
        return elapsed
    }

    @Test func aCancelThatArrivesBeforeItsSearchEndsItOutOfTime() async throws {
        _ = try await Self.cancelASearchBeforeItArrives()
    }

    /// The cancel is kept for its own search, and another search runs without an error. What
    /// that other search finds within its budget is a timing test.
    @Test func aCancelBeforeItsSearchIsKeptForThatSearchAlone() async {
        let service = DecoderService()
        let cancelled = UUID()
        await Self.cancel(cancelled, on: service)

        #expect(await Self.optimize(Fixture.compressible, on: service).2 == nil)
        #expect(await Self.optimize(Fixture.compressible, id: cancelled, on: service).1 == UnchangedReason.outOfTime.rawValue)
    }

    /// A search right after a cancelled one, while the cancelled one's compression runs on in
    /// the engine (#11). Returns the later search's reply: the result, the unchanged reason and
    /// the error.
    static func searchAfterACancelledSearch() async throws -> (Data?, String?, String?) {
        let service = DecoderService()
        let (image, id) = (try Fixture.noise, UUID())
        let left = Overruns()  // Counts the cancelled search's `optimize` call returning.
        DispatchQueue.global().async {
            service.optimize(
                image, id: id, quality: QualityPreset.lossless.rawValue, budgetMilliseconds: 1000,
                removeLocation: true, keepOtherMetadata: false, encoders: EncoderSwitches().bitmask
            ) { _, _, _, _, _ in }
            left.record()
        }
        // Decoding takes about 0.1 s, then one compression about 1.2 s.
        try await Task.sleep(for: .milliseconds(250))
        await Self.cancel(id, on: service)
        #expect(left.value == 0)

        // The later search does not wait for the cancelled one to finish draining. Whether it
        // returns first depends on the machine's speed; the held engine below shows it
        // without a race (`aSearchDoesNotWaitForACancelledSearchToDrain`).
        return await Self.optimize(Fixture.compressible, on: service)
    }

    /// An engine for `DecoderService` whose searches the test holds in the engine until it lets
    /// them go. It records each search's budget, and answers every search with its input,
    /// unchanged. A conversion is held and recorded as a search of its image (#207).
    final class HeldEngine: @unchecked Sendable {
        private let lock = NSLock()
        private var gates: [Data: DispatchSemaphore] = [:]
        /// Each search's budget, nil for none, by image; no entry until one entered.
        private var budgets: [Data: UInt64?] = [:]

        /// Searches of `image` stay in the engine until `release(image)`.
        func hold(_ image: Data) { lock.withLock { gates[image] = DispatchSemaphore(value: 0) } }

        func release(_ image: Data) { lock.withLock { gates[image] }?.signal() }

        /// The budget a search of `image` entered the engine with, `.some(nil)` for none; nil
        /// until one entered.
        func budget(of image: Data) -> UInt64?? { lock.withLock { budgets[image] } }

        func search(_ image: Data, _ options: OptimizeOptions, _: Cancellation) -> OptimizeResult {
            let gate = lock.withLock {
                budgets[image] = options.timeBudgetMs
                return gates[image]
            }
            gate?.wait()
            let report = OptimizeReport(
                inputSize: UInt64(image.count), outputSize: UInt64(image.count), format: .png, score: 100,
                changed: false, unchangedReason: .alreadyOptimal, content: nil)
            return OptimizeResult(bytes: image, report: report, transparent: false)
        }

        func conversion(_ image: Data, _: ImageFormat, _ options: OptimizeOptions) -> Data {
            search(image, options, Cancellation()).bytes
        }

        /// Waits until a search of `image` is in the engine. False if none came. Gives up only
        /// after a hang guard, so it does not depend on the machine's speed: on a 3-core CI
        /// runner, other tests can hold every thread for seconds (#164).
        func untilEntered(_ image: Data) async throws -> Bool {
            let giveUp = ContinuousClock.now + InProcessHelper.hangGuard
            while budget(of: image) == nil {
                guard ContinuousClock.now < giveUp else { return false }
                try await Task.sleep(for: .milliseconds(5))
            }
            return true
        }
    }

    /// A service over `engine`, whose watchdog outlasts any search the test holds.
    static func service(over engine: HeldEngine) -> DecoderService {
        DecoderService(watchdog: .seconds(60), search: engine.search, conversion: engine.conversion)
    }

    /// Distinct images, to tell the held engine's searches apart.
    static func image(_ name: String) -> Data { Data(name.utf8) }

    /// Starts a search of `image` on `service` that `engine` holds, waits until it is in the
    /// engine, then cancels it. Returns its reply.
    static func cancelAHeldSearch(_ image: Data, id: UUID = UUID(), engine: HeldEngine, on service: DecoderService)
        async throws -> (Data?, String?, String?)
    {
        engine.hold(image)
        async let search = Self.optimize(image, id: id, on: service)
        try #require(try await engine.untilEntered(image))
        await Self.cancel(id, on: service)
        return await search
    }

    /// A later search enters the engine while a cancelled one is draining there (#11), with all
    /// of its budget.
    @Test func aSearchDoesNotWaitForACancelledSearchToDrain() async throws {
        let engine = HeldEngine()
        let service = Self.service(over: engine)
        let (cancelled, later) = (Self.image("cancelled"), Self.image("later"))
        #expect(try await Self.cancelAHeldSearch(cancelled, engine: engine, on: service).1 == UnchangedReason.outOfTime.rawValue)

        let laterSearch = Task { await Self.optimize(later, budget: .milliseconds(800), on: service) }
        let entered = try await engine.untilEntered(later)
        engine.release(cancelled)
        _ = await laterSearch.value

        #expect(entered)
        #expect(engine.budget(of: later) == 800)
    }

    /// Two searches cancelled while in the engine, then a third: it enters only once one of the
    /// two has finished draining, so that at most two cancelled searches drain at once (#11).
    /// The time it waited comes off its budget, as the app's request timeout runs from when it
    /// sent the request (#42). With `converting`, the third request is a conversion (#207).
    /// Returns the engine, the third search's image and whether it entered the engine while both
    /// cancelled searches were still there.
    static func searchWhileTwoCancelledSearchesDrain(
        budget: Duration, waiting wait: Duration, converting: Bool = false
    ) async throws -> (HeldEngine, Data, Bool) {
        let engine = HeldEngine()
        let service = Self.service(over: engine)
        let (first, second, third) = (Self.image("first"), Self.image("second"), Self.image("third"))
        _ = try await Self.cancelAHeldSearch(first, engine: engine, on: service)
        _ = try await Self.cancelAHeldSearch(second, engine: engine, on: service)

        let thirdSearch = Task {
            converting
                ? await Self.convert(third, budget: budget, on: service)
                : await Self.optimize(third, budget: budget, on: service)
        }
        try await Task.sleep(for: wait)
        let enteredEarly = engine.budget(of: third) != nil
        engine.release(first)
        #expect(try await engine.untilEntered(third))
        _ = await thirdSearch.value
        engine.release(second)
        return (engine, third, enteredEarly)
    }

    @Test func aSearchWaitsWhileTwoCancelledSearchesAreInTheEngine() async throws {
        let (_, _, enteredEarly) = try await Self.searchWhileTwoCancelledSearchesDrain(
            budget: .seconds(1), waiting: .milliseconds(100))
        #expect(!enteredEarly)
    }

    /// A search with no budget (#172) runs in the engine with no time limit, however long the
    /// limit on budgeted searches.
    @Test func aSearchWithNoBudgetHasNoTimeLimitInTheEngine() async {
        let engine = HeldEngine()
        let image = Self.image("no budget")

        _ = await Self.optimize(image, budget: nil, on: Self.service(over: engine))

        #expect(engine.budget(of: image) == .some(nil))
    }

    /// Only `DecoderHelper.noBudget` means no time limit (#172). Any other negative budget is no
    /// time: the engine searches nothing.
    @Test func aNegativeBudgetOtherThanNoBudgetIsNoTime() async {
        let engine = HeldEngine()
        let image = Self.image("negative budget")

        _ = await Self.optimize(image, budgetMilliseconds: DecoderHelper.noBudget - 1, on: Self.service(over: engine))

        #expect(engine.budget(of: image) == .some(0))
    }

    /// The engine lets the first step of a kind end up to its slack past the budget (#40); the
    /// app's margin past the budget must be longer, or such a step would time out.
    @Test func theLastStepMarginIsLongerThanTheEnginesSlack() {
        #expect(DecoderHelper.lastStepMargin > .milliseconds(lastStepSlackMs()))
    }

    @Test func anHDRImageKeepsItsReasonOverXPC() {
        #expect(ScrunchDecoderProtocol.UnchangedReason(ScrunchEngine.UnchangedReason.hdr) == .hdr)
    }

    /// Calls `request` on a background thread and returns once the service's call has
    /// returned, so the request has ended.
    static func untilReturned(_ request: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { done in
            DispatchQueue.global().async {
                request()
                done.resume()
            }
        }
    }

    /// The app asks an idle helper to exit; with no request in flight, it does (#75).
    @Test func anIdleHelperExitsWhenAsked() async {
        let exits = Overruns()
        let service = DecoderService(onIdle: exits.record)
        await Self.untilReturned { service.decode(Fixture.minimal) { _, _, _, _ in } }

        service.exitIfIdle()
        #expect(exits.value == 1)
    }

    /// A request still in flight, such as a search from another connection, keeps the helper
    /// running; once it ends, the helper exits when asked (#75).
    @Test func aHelperWithARequestInFlightDoesNotExit() async throws {
        let (exits, engine) = (Overruns(), HeldEngine())
        let service = DecoderService(watchdog: .seconds(60), search: engine.search, onIdle: exits.record)
        let held = Self.image("held")
        engine.hold(held)
        let search = Task {
            await Self.untilReturned {
                service.optimize(
                    held, id: UUID(), quality: QualityPreset.balanced.rawValue, budgetMilliseconds: 1000,
                    removeLocation: true, keepOtherMetadata: false, encoders: EncoderSwitches().bitmask
                ) { _, _, _, _, _ in }
            }
        }
        try #require(try await engine.untilEntered(held))

        service.exitIfIdle()
        #expect(exits.value == 0)

        engine.release(held)
        await search.value
        service.exitIfIdle()
        #expect(exits.value == 1)
    }
}

/// The tests above that depend on a budget, a timeout or the watchdog. A Swift timing test lives
/// in a suite whose name ends in `TimingTests`: scripts/test.sh skips those suites in the main
/// run and runs them only in its Timing step. Serialized: the two tests that a wait for
/// draining searches comes off the budget fail when they run at once.
@Suite(.serialized) struct DecoderServiceTimingTests {
    typealias Overruns = DecoderServiceTests.Overruns

    @Test func theWatchdogFiresWhenARequestRunsPastItsDeadline() async {
        let overruns = Overruns()
        let service = DecoderService(watchdog: .milliseconds(50), onOverrun: overruns.record)

        await withCheckedContinuation { done in
            service.stallForTesting(seconds: 0.3) { done.resume() }
        }

        #expect(overruns.value == 1)
    }

    @Test func theWatchdogStaysQuietForARequestThatFinishesInTime() async throws {
        let overruns = Overruns()
        let service = DecoderService(watchdog: .milliseconds(200), onOverrun: overruns.record)

        await withCheckedContinuation { done in
            service.decode(Fixture.minimal) { _, _, _, _ in done.resume() }
        }
        try await Task.sleep(for: .milliseconds(400))

        #expect(overruns.value == 0)
    }

    /// A search with no budget (#172) may run longer than any other request: the request
    /// watchdog does not end it, only the search's own hang guard does.
    @Test func aSearchWithNoBudgetRunsPastTheRequestWatchdog() async throws {
        let (overruns, engine) = (Overruns(), DecoderServiceTests.HeldEngine())
        let service = DecoderService(
            watchdog: .milliseconds(50), searchWatchdog: .seconds(60), onOverrun: overruns.record, search: engine.search)
        let image = DecoderServiceTests.image("long search")
        engine.hold(image)
        async let search = DecoderServiceTests.optimize(image, budget: nil, on: service)
        try #require(try await engine.untilEntered(image))
        try await Task.sleep(for: .milliseconds(300))

        engine.release(image)
        _ = await search
        #expect(overruns.value == 0)
    }

    @Test func theSearchHangGuardFiresWhenASearchWithNoBudgetRunsPastIt() async throws {
        let (overruns, engine) = (Overruns(), DecoderServiceTests.HeldEngine())
        let service = DecoderService(
            watchdog: .seconds(60), searchWatchdog: .milliseconds(50), onOverrun: overruns.record, search: engine.search)
        let image = DecoderServiceTests.image("hung search")
        engine.hold(image)
        async let search = DecoderServiceTests.optimize(image, budget: nil, on: service)
        try #require(try await engine.untilEntered(image))
        try await Task.sleep(for: .milliseconds(300))

        #expect(overruns.value == 1)
        engine.release(image)
        _ = await search
    }

    /// A cancelled search is answered at once, but its last step runs on in the helper; the
    /// watchdog still ends the helper if that step runs too long (#42).
    @Test func theWatchdogStillWatchesACancelledSearchUntilItsStepEnds() async throws {
        let overruns = Overruns()
        let service = DecoderService(watchdog: .milliseconds(400), onOverrun: overruns.record)
        let (image, id) = (try Fixture.noise, UUID())
        async let search = DecoderServiceTests.optimize(image, id: id, quality: .lossless, on: service)
        // Decoding takes about 0.1 s; the compression runs past the watchdog.
        try await Task.sleep(for: .milliseconds(250))

        await DecoderServiceTests.cancel(id, on: service)
        #expect(await search.1 == UnchangedReason.outOfTime.rawValue)
        try await Task.sleep(for: .milliseconds(1000))

        #expect(overruns.value == 1)
    }

    /// Uncancelled, the search runs the whole budget. A later search is not cancelled: within
    /// its budget it finds a smaller image.
    @Test func cancelOptimizeEndsTheSearchInFlightEarlyButNoLaterOne() async throws {
        let service = DecoderService()
        #expect(try await DecoderServiceTests.cancelASearchInFlight(on: service) < DecoderHelper.optimizerBudget / 2)

        let (later, _, _) = await DecoderServiceTests.optimize(Fixture.compressible, on: service)
        #expect(later.map { $0.count < Fixture.compressible.count } == true)
    }

    @Test func aCancelDuringASearchLeavesAnotherSearchRunning() async throws {
        let service = DecoderService()
        let (cancelled, other) = (UUID(), UUID())
        let image = try Fixture.screenshot
        async let first = DecoderServiceTests.optimize(image, id: cancelled, on: service)
        async let second = DecoderServiceTests.optimize(image, id: other, on: service)
        try await Task.sleep(for: .milliseconds(100))

        await DecoderServiceTests.cancel(cancelled, on: service)

        #expect(await first.1 == UnchangedReason.outOfTime.rawValue)
        let (data, _, error) = await second
        #expect(error == nil)
        #expect(data.map { $0.count < image.count } == true)
    }

    @Test func aCancelBeforeItsSearchLeavesAnotherSearchToFindASmallerImage() async {
        let service = DecoderService()
        await DecoderServiceTests.cancel(UUID(), on: service)

        let (data, _, error) = await DecoderServiceTests.optimize(Fixture.compressible, on: service)
        #expect(error == nil)
        #expect(data.map { $0.count < Fixture.compressible.count } == true)
    }

    /// The cancel lands 250 ms in, during a compression of about a second. The later search does
    /// not wait for it, so it has its whole budget and finds a smaller image on every run (#11).
    @Test func aSearchAfterACancelledSearchFindsASmallerImage() async throws {
        let (data, _, error) = try await DecoderServiceTests.searchAfterACancelledSearch()
        #expect(error == nil)
        #expect(data.map { $0.count < Fixture.compressible.count } == true)
        #expect(data?.starts(with: pngSignature) == true)
    }

    /// The third search's wait counts only from when it reaches the queue, which on a busy Mac
    /// can be well after the test starts it: so how much of the 300 ms it waited depends on the
    /// machine.
    @Test func theWaitForACancelledSearchComesOffTheBudget() async throws {
        let (engine, third, _) = try await DecoderServiceTests.searchWhileTwoCancelledSearchesDrain(
            budget: .seconds(1), waiting: .milliseconds(300))
        let budget = try #require(engine.budget(of: third) ?? nil)
        #expect(budget <= 700)
    }

    /// A timed conversion waits behind draining searches as a search does, and the wait comes
    /// off its budget too (#207).
    @Test func theWaitForACancelledSearchComesOffAConversionsBudget() async throws {
        let (engine, third, _) = try await DecoderServiceTests.searchWhileTwoCancelledSearchesDrain(
            budget: .seconds(1), waiting: .milliseconds(300), converting: true)
        let budget = try #require(engine.budget(of: third) ?? nil)
        #expect(budget <= 700)
    }

    @Test func aCancelThatArrivesBeforeItsSearchEndsItWithoutSearching() async throws {
        // Uncancelled, the search runs the whole budget; this one does not start.
        #expect(try await DecoderServiceTests.cancelASearchBeforeItArrives() < DecoderHelper.optimizerBudget / 2)
    }
}
