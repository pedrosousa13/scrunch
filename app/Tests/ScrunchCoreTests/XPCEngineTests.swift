import Foundation
import ImageIO
import ScrunchCore
import ScrunchDecoderProtocol
@testable import ScrunchDecoderService
import Testing

/// Serves an exported object on an in-process anonymous listener, standing in for the helper.
final class InProcessHelper: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let listener = NSXPCListener.anonymous()
    private let exported: NSObject

    /// A limit far past any real request, however slow the machine: it only stops a test that
    /// hangs. Limits that a test does not check use it, so the test does not depend on speed
    /// (#206).
    static let hangGuard: Duration = .seconds(300)

    init(_ exported: NSObject = DecoderService(watchdog: hangGuard)) {
        self.exported = exported
        super.init()
        listener.delegate = self
        listener.resume()
    }

    /// An in-process helper never exits, so by default do not wait for it after a timeout. The
    /// request timeout is a hang guard unless the test gives one. Video jobs hold a fake system
    /// activity unless the test gives one (#132), so tests keep no real one.
    func engine(
        timeout: Duration = hangGuard, helperWatchdog: Duration = .zero,
        keepAwake: KeepAwake = KeepAwake(activity: FakeSystemActivity())
    ) -> XPCEngine {
        // The engine keeps the helper alive: the listener holds its delegate weakly.
        XPCEngine(timeout: timeout, helperWatchdog: helperWatchdog, searchWatchdog: helperWatchdog, keepAwake: keepAwake) {
            NSXPCConnection(listenerEndpoint: self.listener.endpoint)
        }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        DecoderService.configure(connection, exporting: exported)
        return true
    }
}

@Suite struct XPCEngineTests {
    @Test func decodesAPNGToRGBAPixels() async throws {
        let image = try await InProcessHelper().engine().decode(Fixture.compressible)

        #expect(image.width == 64)
        #expect(image.height == 64)
        #expect(image.rgba.count == 64 * 64 * 4)
    }

    @Test func convertsAJPEGToAPNGWithTheSamePixels() async throws {
        let engine = InProcessHelper().engine()

        let png = try await engine.convert(Fixture.photoJPEG, to: .png, quality: .lossless, metadata: MetadataPolicy())

        #expect(png.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        #expect(try await engine.decode(png) == engine.decode(Fixture.photoJPEG))
    }

    /// The fast tier has no budget. The final tier's half, which needs its search to find a
    /// smaller PNG within the budget, is a timing test.
    @Test func theFastTierReportsWhetherAnImageHasTransparentPixels() async throws {
        try await Self.expectTransparencyReported { engine, png in try await engine.optimizeFast(png, metadata: MetadataPolicy()) }
    }

    static func expectTransparencyReported(by tier: (XPCEngine, Data) async throws -> OptimizeOutcome) async throws {
        let engine = InProcessHelper().engine()

        for (png, transparent) in [(try Fixture.transparentPNG, true), (Fixture.compressible, false)] {
            guard case let .changed(_, reported, _) = try await tier(engine, png) else {
                Issue.record("expected a smaller PNG")
                continue
            }
            #expect(reported == transparent)
        }
    }

    /// The engine's score comes back with the result (#153): a Balanced JPEG meets Balanced's
    /// target and is not pixel-identical; the fast tier's lossless PNG is, so it scores 100.
    @Test func theScoreOfAResultComesBackWithIt() async throws {
        let engine = InProcessHelper().engine()

        guard case let .changed(_, _, balanced) = try await engine.optimize(
            Fixture.photoJPEG, quality: .balanced, metadata: MetadataPolicy(), budget: nil
        ), case let .changed(_, _, fast) = try await engine.optimizeFast(Fixture.compressible, metadata: MetadataPolicy())
        else {
            Issue.record("expected both images to shrink")
            return
        }
        let score = try #require(balanced)
        #expect(score >= 80 && score < 100)
        #expect(fast == 100)
    }

    @Test func aConversionTheEngineRefusesFails() async {
        await #expect(throws: EngineFailure.self) {
            try await InProcessHelper().engine().convert(
                Data("not an image".utf8), to: .jpeg, quality: .balanced, metadata: MetadataPolicy()
            )
        }
    }
}

/// Holds its first request unanswered until `answerTheFirst()`; answers later ones like the
/// real helper.
final class StallsOnce: NSObject, DecoderXPC, @unchecked Sendable {
    private let lock = NSLock()
    private var held = false
    /// Answers the first request; it keeps that request's reply, so XPC does not complain that
    /// the reply was dropped.
    private var first: (@Sendable () -> Void)?
    private let real = DecoderService(watchdog: InProcessHelper.hangGuard)

    /// Whether the first request has arrived.
    var holdsTheFirst: Bool { lock.withLock { held } }

    func answerTheFirst() {
        let answer = lock.withLock {
            defer { first = nil }
            return first
        }
        answer?()
    }

    /// Runs `answer` now, unless this is the first request.
    private func answer(_ answer: @escaping @Sendable () -> Void) {
        let isFirst = lock.withLock {
            guard !held else { return false }
            held = true
            first = answer
            return true
        }
        if !isFirst { answer() }
    }

    func optimize(
        _ image: Data, id: UUID, quality: String, budgetMilliseconds: Int, removeLocation: Bool, keepOtherMetadata: Bool,
        encoders: Int,
        reply: @escaping @Sendable (Data?, Bool, NSNumber?, String?, String?) -> Void
    ) {
        answer {
            self.real.optimize(
                image, id: id, quality: quality, budgetMilliseconds: budgetMilliseconds, removeLocation: removeLocation,
                keepOtherMetadata: keepOtherMetadata, encoders: encoders, reply: reply
            )
        }
    }

    /// Fit under (#121) is not part of what this fake helper tests.
    func fitUnder(
        _ image: Data, id: UUID, maxBytes: Int, format: String, quality: String, removeLocation: Bool,
        keepOtherMetadata: Bool, encoders: Int,
        reply: @escaping @Sendable (Data?, Bool, String?, String?) -> Void
    ) {
        reply(nil, false, nil, "not in this fake")
    }

    func cancelOptimize(id: UUID, reply: @escaping @Sendable () -> Void) {
        real.cancelOptimize(id: id, reply: reply)
    }

    func optimizeFast(
        _ image: Data, removeLocation: Bool, keepOtherMetadata: Bool, encoders: Int,
        reply: @escaping @Sendable (Data?, Bool, NSNumber?, String?, String?) -> Void
    ) {
        answer {
            self.real.optimizeFast(
                image, removeLocation: removeLocation, keepOtherMetadata: keepOtherMetadata, encoders: encoders, reply: reply
            )
        }
    }

    func convert(
        _ image: Data, id: UUID, format: String, quality: String, budgetMilliseconds: Int, removeLocation: Bool, keepOtherMetadata: Bool, encoders: Int,
        reply: @escaping @Sendable (Data?, String?, String?) -> Void
    ) {
        answer {
            self.real.convert(
                image, id: id, format: format, quality: quality, budgetMilliseconds: budgetMilliseconds, removeLocation: removeLocation,
                keepOtherMetadata: keepOtherMetadata, encoders: encoders, reply: reply
            )
        }
    }

    func downscale(
        _ image: Data, cropX: Int, cropY: Int, cropWidth: Int, cropHeight: Int, percent: Int, longestSide: Int,
        quality: String, budgetMilliseconds: Int, removeLocation: Bool, keepOtherMetadata: Bool, encoders: Int,
        reply: @escaping @Sendable (Data?, Int, Int, Bool, String?) -> Void
    ) {
        reply(nil, 0, 0, false, "unused")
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

    func decode(_ image: Data, reply: @escaping @Sendable (Data?, Int, Int, String?) -> Void) {
        answer { self.real.decode(image, reply: reply) }
    }

    func exitIfIdle() {}

    #if DEBUG
    func crashForTesting(reply: @escaping @Sendable () -> Void) {}
    func stallForTesting(seconds: Double, reply: @escaping @Sendable () -> Void) {}
    func processIDForTesting(reply: @escaping @Sendable (Int32) -> Void) {}
    func stallsInProgressForTesting(reply: @escaping @Sendable (Int) -> Void) {}
    func compressionsRunningForTesting(reply: @escaping @Sendable (Int) -> Void) {}
    #endif
}

extension XPCEngineTests {
    /// A request the helper does not answer times out, and the next one works. Returns how long
    /// the request that timed out took.
    static func timeOutARequest() async throws -> Duration {
        let engine = InProcessHelper(StallsOnce()).engine(timeout: .milliseconds(200))

        let start = ContinuousClock.now
        await #expect(throws: EngineFailure.timedOut) { try await engine.decode(Fixture.minimal) }
        let elapsed = ContinuousClock.now - start

        let image = try await engine.decode(Fixture.minimal)
        #expect(image.width == 1)
        return elapsed
    }

    @Test func invalidInputIsRejectedWithAReadableReason() async {
        let engine = InProcessHelper().engine()

        await #expect(throws: EngineFailure.rejected("not an image format Scrunch decodes")) {
            try await engine.decode(Data("not an image".utf8))
        }
        await #expect(throws: EngineFailure.self) { try await engine.optimize(Data("x".utf8), quality: .balanced, metadata: MetadataPolicy(), budget: DecoderHelper.optimizerBudget) }
    }

    /// The final tier's search has no budget (#172): it reaches the engine with no time limit.
    @Test func aSearchWithNoBudgetReachesTheEngineWithNoTimeLimit() async throws {
        let held = DecoderServiceTests.HeldEngine()
        let engine = InProcessHelper(DecoderServiceTests.service(over: held)).engine()
        let image = DecoderServiceTests.image("no budget")

        _ = try await engine.optimize(image, quality: .smallest, metadata: MetadataPolicy(), budget: nil)

        #expect(held.budget(of: image) == .some(nil))
    }

    @Test func theBudgetReachesTheEngine() async throws {
        let engine = InProcessHelper().engine()

        let outcome = try await engine.optimize(Fixture.compressible, quality: .lossless, metadata: MetadataPolicy(), budget: .zero)

        #expect(outcome == .unchanged(.outOfTime))
    }

    /// A JPEG has no fast lossless step: with all its metadata kept, the fast tier leaves it.
    @Test func theFastTierShrinksAPNGLosslesslyAndLeavesAJPEG() async throws {
        let engine = InProcessHelper().engine()

        guard case let .changed(smaller, _, _) = try await engine.optimizeFast(Fixture.compressible, metadata: MetadataPolicy()) else {
            Issue.record("expected a smaller PNG")
            return
        }
        #expect(try await engine.decode(smaller) == engine.decode(Fixture.compressible))
        #expect(try await engine.optimizeFast(Fixture.photoJPEG, metadata: Self.keepAll) == .unchanged(.alreadyOptimal))
    }

    /// The photo's EXIF (its camera, among others) goes by default, in every request, and stays
    /// when the settings keep it.
    @Test func theMetadataSettingsReachTheEngine() async throws {
        let engine = InProcessHelper().engine()

        guard case let .changed(fast, _, _) = try await engine.optimizeFast(Fixture.photoJPEG, metadata: MetadataPolicy()),
              case let .changed(final, _, _) = try await engine.optimize(Fixture.photoJPEG, quality: .lossless, metadata: MetadataPolicy(), budget: DecoderHelper.optimizerBudget)
        else {
            Issue.record("expected the EXIF to go")
            return
        }
        let png = try await engine.convert(Fixture.photoJPEG, to: .png, quality: .lossless, metadata: MetadataPolicy())
        let kept = try await engine.convert(Fixture.photoJPEG, to: .png, quality: .lossless, metadata: Self.keepAll)

        for image in [fast, final, png] {
            #expect(Self.cameraMake(image) == nil)
        }
        #expect(Self.cameraMake(Fixture.photoJPEG) != nil)
        #expect(Self.cameraMake(kept) == Self.cameraMake(Fixture.photoJPEG))
    }

    static let keepAll = MetadataPolicy(removeLocation: false, keepOther: true)

    /// The photo marked as a gain-map HDR JPEG by XMP in the hdrgm namespace, with a GPS
    /// position in the same XMP.
    static var hdrPhoto: Data {
        let xmp = Data("http://ns.adobe.com/xap/1.0/\0".utf8) + Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">\
            <rdf:Description xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/" \
            xmlns:exif="http://ns.adobe.com/exif/1.0/" hdrgm:Version="1.0" exif:GPSLatitude="38,43.2057N"/>\
            </rdf:RDF></x:xmpmeta>
            """.utf8)
        let length = UInt16(xmp.count + 2)
        let segment = Data([0xFF, 0xE1, UInt8(length >> 8), UInt8(length & 0xFF)]) + xmp
        let jpeg = Fixture.photoJPEG
        return jpeg.prefix(2) + segment + jpeg.dropFirst(2)
    }

    /// The HDR photo keeps its size, with the metadata the default policy removes blanked
    /// where it is, the location among it.
    @Test func anHDRPhotoComesBackWithItsMetadataRemoved() async throws {
        let engine = InProcessHelper().engine()
        let input = Self.hdrPhoto

        guard case let .hdrMetadataRemoved(blanked) = try await engine.optimize(input, quality: .smallest, metadata: MetadataPolicy(), budget: DecoderHelper.optimizerBudget)
        else {
            Issue.record("expected the metadata to go, blanked where it is")
            return
        }
        let kept = try await engine.optimize(input, quality: .smallest, metadata: Self.keepAll, budget: DecoderHelper.optimizerBudget)

        #expect(blanked.count == input.count)
        #expect(blanked.range(of: Data("38,43.2057N".utf8)) == nil)
        #expect(kept == .unchanged(.hdr))
    }

    /// A gain map JPEG the final tier can split and rebuild comes back smaller and still HDR
    /// (#171), told apart from an image whose metadata was only blanked at the same size.
    @Test(arguments: [try Fixture.isoGainMapJPEG, try Fixture.appleGainMapJPEG])
    func anHDRPhotoThatShrinksComesBackSmallerAndStillHDR(input: Data) async throws {
        let outcome = try await InProcessHelper().engine().optimize(input, quality: .balanced, metadata: MetadataPolicy(), budget: nil)

        guard case let .hdrShrunk(shrunk, _) = outcome else {
            Issue.record("expected a smaller HDR image, got \(outcome)")
            return
        }
        #expect(shrunk.count < input.count)
    }

    /// With "Shrink HDR images" off (#171), the request tells the engine so, and a gain map JPEG
    /// that would shrink comes back with its metadata blanked in place, at the same size.
    @Test(arguments: [try Fixture.isoGainMapJPEG, try Fixture.appleGainMapJPEG])
    func withShrinkHDROffAnHDRPhotoComesBackBlankedInPlace(input: Data) async throws {
        let outcome = try await InProcessHelper().engine()
            .optimize(input, quality: .balanced, metadata: MetadataPolicy(), budget: nil, encoders: EncoderSwitches(shrinkHDR: false))

        guard case let .hdrMetadataRemoved(blanked) = outcome else {
            Issue.record("expected the metadata blanked in place, got \(outcome)")
            return
        }
        #expect(blanked.count == input.count)
    }

    /// A GPS position inside the gain map's settings, in a layout that is not blanked on its
    /// own, takes the settings with it: the helper says the image is no longer HDR.
    @Test func anHDRPhotoThatLosesItsGainMapSettingsSaysSo() async throws {
        let xmp = Data("http://ns.adobe.com/xap/1.0/\0".utf8) + Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">\
            <rdf:Description xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/" \
            xmlns:exif="http://ns.adobe.com/exif/1.0/" hdrgm:Version="1.0" exif:GPSLatitude = "38,43.2057N"/>\
            </rdf:RDF></x:xmpmeta>
            """.utf8)
        let length = UInt16(xmp.count + 2)
        let segment = Data([0xFF, 0xE1, UInt8(length >> 8), UInt8(length & 0xFF)]) + xmp
        let input = Fixture.photoJPEG.prefix(2) + segment + Fixture.photoJPEG.dropFirst(2)

        let outcome = try await InProcessHelper().engine().optimize(input, quality: .smallest, metadata: MetadataPolicy(), budget: DecoderHelper.optimizerBudget)

        guard case let .hdrFlattened(blanked) = outcome else {
            Issue.record("expected the HDR loss to be reported, got \(outcome)")
            return
        }
        #expect(blanked.count == input.count)
        #expect(blanked.range(of: Data("38,43.2057N".utf8)) == nil)
    }

    /// The camera make in the image's EXIF, read with ImageIO.
    static func cameraMake(_ image: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(image as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
        else { return nil }
        return tiff[kCGImagePropertyTIFFMake as String] as? String
    }
}

extension XPCEngineTests {
    /// Cancels a request the helper does not answer. Returns how long it took to fail.
    static func cancelARequest() async throws -> Duration {
        let helper = StallsOnce()
        let engine = InProcessHelper(helper).engine()

        let start = ContinuousClock.now
        let task = Task { try await engine.optimize(Fixture.compressible, quality: .balanced, metadata: MetadataPolicy(), budget: DecoderHelper.optimizerBudget) }
        try await eventually { helper.holdsTheFirst }
        task.cancel()

        await #expect(throws: EngineFailure.cancelled) { try await task.value }
        return ContinuousClock.now - start
    }

    @Test func aCancelledRequestFailsAsCancelled() async throws {
        _ = try await Self.cancelARequest()
    }

    /// Cancels a request that waits for a stuck helper to exit. Returns how long it took to fail.
    static func cancelARequestWaitingForAStuckHelper() async throws -> Duration {
        // The helper never exits, so the next request would wait the whole watchdog.
        let engine = InProcessHelper(StallsOnce()).engine(timeout: .milliseconds(200), helperWatchdog: InProcessHelper.hangGuard)
        await #expect(throws: EngineFailure.timedOut) { try await engine.decode(Fixture.minimal) }

        let start = ContinuousClock.now
        let task = Task { try await engine.decode(Fixture.minimal) }
        try await eventually { engine.requestsWaitingForAStuckHelperForTesting == 1 }
        task.cancel()

        await #expect(throws: EngineFailure.cancelled) { try await task.value }
        return ContinuousClock.now - start
    }

    @Test func aRequestWaitingForAStuckHelperFailsAsCancelledWhenCancelled() async throws {
        _ = try await Self.cancelARequestWaitingForAStuckHelper()
    }

    /// Cancels a request that the helper then finishes, and sends the next. Returns how long
    /// the next took.
    static func requestAfterACancelledRequestTheHelperFinishes() async throws -> Duration {
        // The helper never exits, so waiting for it would take the whole watchdog.
        let helper = StallsOnce()
        let engine = InProcessHelper(helper).engine(helperWatchdog: InProcessHelper.hangGuard)
        let task = Task { try await engine.decode(Fixture.minimal) }
        try await eventually { helper.holdsTheFirst }
        task.cancel()
        await #expect(throws: EngineFailure.cancelled) { try await task.value }

        let start = ContinuousClock.now
        let next = Task { try await engine.decode(Fixture.minimal) }
        try await eventually { engine.requestsWaitingForAStuckHelperForTesting == 1 }
        helper.answerTheFirst()
        let image = try await next.value
        #expect(image.width == 1)
        return ContinuousClock.now - start
    }

    @Test func aCancelledRequestThatTheHelperFinishesDoesNotFailTheNext() async throws {
        _ = try await Self.requestAfterACancelledRequestTheHelperFinishes()
    }
}

extension XPCEngineTests {
    /// Cancels a search, then sends a fast request. Returns how long the fast request took.
    static func requestAfterACancelledSearch() async throws -> Duration {
        // The helper never exits, so without ending the search the next request waits until
        // the search has used its budget. The budget is long, so the search is still running
        // when the cancel lands, however busy the machine.
        let budget = DecoderServiceTests.longBudget
        let engine = InProcessHelper(DecoderServiceTests.longSearches()).engine(helperWatchdog: InProcessHelper.hangGuard)
        let image = try Fixture.screenshot
        let task = Task { try await engine.optimize(image, quality: .smallest, metadata: MetadataPolicy(), budget: budget) }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        await #expect(throws: EngineFailure.cancelled) { try await task.value }

        let start = ContinuousClock.now
        _ = try await engine.optimizeFast(Fixture.compressible, metadata: MetadataPolicy())
        return ContinuousClock.now - start
    }

    @Test func cancellingASearchFailsItAsCancelledAndTheNextRequestWorks() async throws {
        _ = try await Self.requestAfterACancelledSearch()
    }
}

/// The tests above that depend on a budget or a timeout. A Swift timing test lives in a suite
/// whose name ends in `TimingTests`: scripts/test.sh skips those suites in the main run and runs
/// them only in its Timing step.
@Suite struct XPCEngineTimingTests {
    /// The next request must finish within the same 200 ms timeout.
    /// A search with no budget (#172) outlasts the request timeout: only its hang guard ends it.
    @Test func aSearchWithNoBudgetIsNotEndedByTheRequestTimeout() async throws {
        let held = DecoderServiceTests.HeldEngine()
        let engine = InProcessHelper(DecoderServiceTests.service(over: held)).engine(timeout: .milliseconds(100))
        let image = DecoderServiceTests.image("long search")
        held.hold(image)
        let search = Task { try await engine.optimize(image, quality: .smallest, metadata: MetadataPolicy(), budget: nil) }
        try #require(try await held.untilEntered(image))
        try await Task.sleep(for: .milliseconds(400))

        held.release(image)
        #expect(try await search.value == .unchanged(.alreadyOptimal))
    }

    @Test func aRequestTheHelperDoesNotAnswerTimesOutWithinTwoSecondsAndTheNextOneWorks() async throws {
        #expect(try await XPCEngineTests.timeOutARequest() < .seconds(2))
    }

    /// The search must find a smaller PNG within the budget.
    @Test func optimizeReturnsTheSmallerImageOrNilWhenItDoesNotShrink() async throws {
        let engine = InProcessHelper().engine()

        guard case let .changed(smaller, _, _) = try await engine.optimize(Fixture.compressible, quality: .lossless, metadata: MetadataPolicy(), budget: DecoderHelper.optimizerBudget) else {
            Issue.record("expected a smaller PNG")
            return
        }
        #expect(smaller.count < Fixture.compressible.count)
        #expect(try await engine.optimize(Fixture.minimal, quality: .balanced, metadata: MetadataPolicy(), budget: DecoderHelper.optimizerBudget) == .unchanged(.alreadyOptimal))
    }

    @Test func theFinalTierReportsWhetherAnImageHasTransparentPixels() async throws {
        try await XPCEngineTests.expectTransparencyReported { engine, png in
            try await engine.optimize(png, quality: .lossless, metadata: MetadataPolicy(), budget: DecoderHelper.optimizerBudget)
        }
    }

    /// Smallest must find a JPEG smaller than the lossless rewrite within the budget.
    @Test func theQualityPresetReachesTheEngine() async throws {
        let engine = InProcessHelper().engine()

        guard case let .changed(lossless, _, _) = try await engine.optimize(Fixture.photoJPEG, quality: .lossless, metadata: XPCEngineTests.keepAll, budget: DecoderHelper.optimizerBudget),
              case let .changed(smallest, _, _) = try await engine.optimize(Fixture.photoJPEG, quality: .smallest, metadata: MetadataPolicy(), budget: DecoderHelper.optimizerBudget)
        else {
            Issue.record("expected smaller JPEGs")
            return
        }

        // Lossless rewrites the JPEG with the same pixels (#30); Smallest re-encodes it smaller.
        #expect(lossless.count < Fixture.photoJPEG.count)
        #expect(try await engine.decode(lossless) == engine.decode(Fixture.photoJPEG))
        #expect(smallest.count < lossless.count)
        #expect(smallest.starts(with: [0xFF, 0xD8, 0xFF]))
    }

    @Test func aCancelledRequestReturnsAtOnce() async throws {
        #expect(try await XPCEngineTests.cancelARequest() < .seconds(2))
    }

    @Test func aRequestWaitingForAStuckHelperReturnsAtOnceWhenCancelled() async throws {
        #expect(try await XPCEngineTests.cancelARequestWaitingForAStuckHelper() < .seconds(2))
    }

    @Test func aCancelledRequestThatTheHelperFinishesDoesNotHoldUpTheNext() async throws {
        #expect(try await XPCEngineTests.requestAfterACancelledRequestTheHelperFinishes() < .seconds(2))
    }

    @Test func cancellingASearchEndsItInTheHelperSoTheNextRequestStartsAtOnce() async throws {
        #expect(try await XPCEngineTests.requestAfterACancelledSearch() < .milliseconds(400))
    }
}

/// Holds each `optimize` and `convert` until a `cancelOptimize` names its ID, then answers it
/// out of time. Records the IDs of each, in the order they arrive, and the connection each
/// arrived on.
final class AnswersWhenCancelled: NSObject, DecoderXPC, @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [UUID: @Sendable () -> Void] = [:]
    private var searched: [UUID] = []
    private var converted: [UUID] = []
    private var resized: [UUID] = []
    private var shrunk: [UUID] = []
    private var silenced: [UUID] = []
    private var fitted: [UUID] = []
    private var cancelled: [UUID] = []
    /// False to answer each video shrink and Remove audio at once, as the helper answers one
    /// that a cancel ended (#133), instead of holding it.
    private let holdsVideos: Bool

    init(holdsVideos: Bool = true) {
        self.holdsVideos = holdsVideos
    }
    private var webmDecoded: [VideoConvertRequest] = []
    /// Each Convert to WebM (#130) request, as the helper decoded it.
    var webmRequests: [VideoConvertRequest] { lock.withLock { webmDecoded } }
    /// The `timeout` of each Convert to WebM request, as the helper decoded it.
    var webmWaits: [Duration] { webmRequests.map(\.timeout) }
    private var arrivedOn: [UUID: [ObjectIdentifier?]] = [:]
    var searches: [UUID] { lock.withLock { searched } }
    var conversions: [UUID] { lock.withLock { converted } }
    var resizes: [UUID] { lock.withLock { resized } }
    var videoShrinks: [UUID] { lock.withLock { shrunk } }
    var audioRemovals: [UUID] { lock.withLock { silenced } }
    var pdfFits: [UUID] { lock.withLock { fitted } }
    var cancels: [UUID] { lock.withLock { cancelled } }
    /// The connections the requests with this ID arrived on: the request's, then its cancel's.
    func connections(of id: UUID) -> [ObjectIdentifier?] { lock.withLock { arrivedOn[id, default: []] } }

    private func record(_ id: UUID) {
        arrivedOn[id, default: []].append(NSXPCConnection.current().map(ObjectIdentifier.init))
    }

    func optimize(
        _ image: Data, id: UUID, quality: String, budgetMilliseconds: Int, removeLocation: Bool, keepOtherMetadata: Bool,
        encoders: Int,
        reply: @escaping @Sendable (Data?, Bool, NSNumber?, String?, String?) -> Void
    ) {
        lock.withLock {
            searched.append(id)
            record(id)
            pending[id] = { reply(nil, false, nil, UnchangedReason.outOfTime.rawValue, nil) }
        }
    }

    /// Fit under (#121) is not part of what this fake helper tests.
    func fitUnder(
        _ image: Data, id: UUID, maxBytes: Int, format: String, quality: String, removeLocation: Bool,
        keepOtherMetadata: Bool, encoders: Int,
        reply: @escaping @Sendable (Data?, Bool, String?, String?) -> Void
    ) {
        reply(nil, false, nil, "not in this fake")
    }

    func cancelOptimize(id: UUID, reply: @escaping @Sendable () -> Void) {
        let request = lock.withLock {
            cancelled.append(id)
            record(id)
            return pending.removeValue(forKey: id)
        }
        request?()
        reply()
    }

    func optimizeFast(
        _ image: Data, removeLocation: Bool, keepOtherMetadata: Bool, encoders: Int,
        reply: @escaping @Sendable (Data?, Bool, NSNumber?, String?, String?) -> Void
    ) {
        reply(nil, false, nil, UnchangedReason.alreadyOptimal.rawValue, nil)
    }

    func convert(
        _ image: Data, id: UUID, format: String, quality: String, budgetMilliseconds: Int, removeLocation: Bool, keepOtherMetadata: Bool, encoders: Int,
        reply: @escaping @Sendable (Data?, String?, String?) -> Void
    ) {
        lock.withLock {
            converted.append(id)
            record(id)
            pending[id] = { reply(nil, UnchangedReason.outOfTime.rawValue, nil) }
        }
    }

    func downscale(
        _ image: Data, cropX: Int, cropY: Int, cropWidth: Int, cropHeight: Int, percent: Int, longestSide: Int,
        quality: String, budgetMilliseconds: Int, removeLocation: Bool, keepOtherMetadata: Bool, encoders: Int,
        reply: @escaping @Sendable (Data?, Int, Int, Bool, String?) -> Void
    ) {
        reply(nil, 0, 0, false, "unused")
    }

    func shownSize(_ image: Data, reply: @escaping @Sendable (Int, Int, String?) -> Void) { reply(0, 0, "unused") }

    /// Holds each video shrink (#133) and resize (#129) until a `cancelOptimize` names its ID,
    /// then answers it as the helper answers one that a cancel ended.
    func shrinkVideo(_ request: VideoRequest, reply: @escaping @Sendable (VideoReply?, String?) -> Void) {
        guard holdsVideos else { return reply(nil, DecoderHelper.cancelled) }
        lock.withLock {
            if request.size == nil { shrunk.append(request.id) } else { resized.append(request.id) }
            pending[request.id] = { reply(nil, DecoderHelper.cancelled) }
        }
    }

    /// Answers each Convert to GIF or WebM at once, as the helper answers one that a cancel ended.
    func convertVideoToGIF(_ request: VideoConvertRequest, reply: @escaping @Sendable (Int, String?) -> Void) {
        reply(0, DecoderHelper.cancelled)
    }
    func convertVideoToWebM(_ request: VideoConvertRequest, reply: @escaping @Sendable (Int, String?) -> Void) {
        lock.withLock { webmDecoded.append(request) }
        reply(0, DecoderHelper.cancelled)
    }
    /// Holds each Remove audio (#133) as a video shrink.
    func removeAudio(_ request: AudioRemovalRequest, reply: @escaping @Sendable (Int, String?) -> Void) {
        guard holdsVideos else { return reply(0, DecoderHelper.cancelled) }
        lock.withLock {
            silenced.append(request.id)
            pending[request.id] = { reply(0, DecoderHelper.cancelled) }
        }
    }

    func shrinkPDF(_ request: PDFRequest, reply: @escaping @Sendable (PDFReply?, String?) -> Void) { reply(nil, "unused") }
    /// Holds each PDF's Fit under (#136) until a `cancelOptimize` names its ID, then answers it
    /// as the helper answers one that a cancel ended.
    func fitPDF(_ request: PDFRequest, maxBytes: Int, reply: @escaping @Sendable (PDFFitReply?, String?) -> Void) {
        lock.withLock {
            fitted.append(request.id)
            pending[request.id] = { reply(nil, DecoderHelper.cancelled) }
        }
    }

    func decode(_ image: Data, reply: @escaping @Sendable (Data?, Int, Int, String?) -> Void) {
        reply(nil, 0, 0, "unused")
    }

    func exitIfIdle() {}

    #if DEBUG
    func crashForTesting(reply: @escaping @Sendable () -> Void) {}
    func stallForTesting(seconds: Double, reply: @escaping @Sendable () -> Void) {}
    func processIDForTesting(reply: @escaping @Sendable (Int32) -> Void) {}
    func stallsInProgressForTesting(reply: @escaping @Sendable (Int) -> Void) {}
    func compressionsRunningForTesting(reply: @escaping @Sendable (Int) -> Void) {}
    #endif
}

extension XPCEngineTests {
    /// Waits until `condition` holds. Gives up only after a hang guard, so it does not depend on
    /// the machine's speed (#206).
    static func eventually(_ condition: () -> Bool) async throws {
        let giveUp = ContinuousClock.now + InProcessHelper.hangGuard
        while !condition() {
            try #require(ContinuousClock.now < giveUp, "timed out")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Each `optimize` carries an ID of its own, and a cancelled one asks the helper to end that
    /// search alone (#42).
    @Test func cancellingASearchAsksTheHelperToEndThatSearchAlone() async throws {
        let helper = AnswersWhenCancelled()
        let engine = InProcessHelper(helper).engine(helperWatchdog: InProcessHelper.hangGuard)
        let first = Task { try await engine.optimize(Fixture.minimal, quality: .smallest, metadata: MetadataPolicy(), budget: DecoderHelper.optimizerBudget) }
        try await Self.eventually { helper.searches.count == 1 }
        let second = Task { try await engine.optimize(Fixture.minimal, quality: .smallest, metadata: MetadataPolicy(), budget: DecoderHelper.optimizerBudget) }
        try await Self.eventually { helper.searches.count == 2 }
        let ids = helper.searches
        #expect(ids[0] != ids[1])

        second.cancel()
        await #expect(throws: EngineFailure.cancelled) { try await second.value }
        try await Self.eventually { helper.cancels.count == 1 }
        #expect(helper.cancels == [ids[1]])

        first.cancel()
        await #expect(throws: EngineFailure.cancelled) { try await first.value }
        try await Self.eventually { helper.cancels.count == 2 }
        #expect(helper.cancels == [ids[1], ids[0]])
    }

    /// A cancelled conversion asks the helper to end it by its ID, as a search (#207), on another
    /// connection than the conversion's: the helper answers one connection's requests in order.
    @Test func cancellingAConversionAsksTheHelperToEndItOnAnotherConnection() async throws {
        let helper = AnswersWhenCancelled()
        let engine = InProcessHelper(helper).engine(helperWatchdog: InProcessHelper.hangGuard)
        let conversion = Task {
            try await engine.convert(
                Fixture.minimal, to: .avif, quality: .balanced, metadata: MetadataPolicy(), budget: nil, encoders: EncoderSwitches()
            )
        }
        try await Self.eventually { helper.conversions.count == 1 }

        conversion.cancel()
        await #expect(throws: EngineFailure.cancelled) { try await conversion.value }
        try await Self.eventually { helper.cancels.count == 1 }
        let id = try #require(helper.conversions.first)
        #expect(helper.cancels == [id])
        let connections = helper.connections(of: id)
        #expect(connections.count == 2 && connections[0] != nil && connections[0] != connections[1])
    }

    /// A cancelled video resize (#129) asks the helper to end it by its ID, as a Convert to GIF,
    /// so the helper stops encoding and the next request does not wait behind it.
    @Test func cancellingAVideoResizeAsksTheHelperToEndIt() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "resize-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (inputURL, outputURL) = (folder.appending(path: "in.mov"), folder.appending(path: "out.mov"))
        try Data().write(to: inputURL)
        try Data().write(to: outputURL)
        let input = try FileHandle(forReadingFrom: inputURL)
        let output = try FileHandle(forUpdating: outputURL)
        let helper = AnswersWhenCancelled()
        let engine = InProcessHelper(helper).engine(helperWatchdog: InProcessHelper.hangGuard)
        let resize = Task {
            try await engine.resizeVideo(
                input: input, output: output, type: .mov, quality: .balanced, metadata: MetadataPolicy(),
                size: PixelSize(width: 1440, height: 810), crop: nil
            )
        }
        try await Self.eventually { helper.resizes.count == 1 }

        resize.cancel()
        await #expect(throws: EngineFailure.cancelled) { try await resize.value }
        try await Self.eventually { helper.cancels.count == 1 }
        #expect(helper.cancels == helper.resizes)
    }

    /// A cancelled video shrink (#133) asks the helper to end it by its ID, as a resize, so the
    /// helper stops encoding and the next request does not wait behind it.
    @Test func cancellingAVideoShrinkAsksTheHelperToEndIt() async throws {
        try await Self.withVideoHandles { input, output in
            let helper = AnswersWhenCancelled()
            let engine = InProcessHelper(helper).engine(helperWatchdog: InProcessHelper.hangGuard)
            let shrink = Task {
                try await engine.shrinkVideo(
                    input: input, output: output, type: .mov, quality: .balanced, metadata: MetadataPolicy()
                )
            }
            try await Self.eventually { helper.videoShrinks.count == 1 }

            shrink.cancel()
            await #expect(throws: EngineFailure.cancelled) { try await shrink.value }
            try await Self.eventually { helper.cancels.count == 1 }
            #expect(helper.cancels == helper.videoShrinks)
        }
    }

    /// A cancelled Remove audio (#133) asks the helper to end it by its ID, as a video shrink.
    @Test func cancellingARemoveAudioAsksTheHelperToEndIt() async throws {
        try await Self.withVideoHandles { input, output in
            let helper = AnswersWhenCancelled()
            let engine = InProcessHelper(helper).engine(helperWatchdog: InProcessHelper.hangGuard)
            let removal = Task {
                try await engine.removeAudio(input: input, output: output, type: .mov, metadata: MetadataPolicy())
            }
            try await Self.eventually { helper.audioRemovals.count == 1 }

            removal.cancel()
            await #expect(throws: EngineFailure.cancelled) { try await removal.value }
            try await Self.eventually { helper.cancels.count == 1 }
            #expect(helper.cancels == helper.audioRemovals)
        }
    }

    /// A cancelled Fit under of a PDF (#136) asks the helper to end it by its ID, as a video
    /// shrink, so the helper stops after the step it is in.
    @Test func cancellingAPDFFitAsksTheHelperToEndIt() async throws {
        try await Self.withVideoHandles { input, output in
            let helper = AnswersWhenCancelled()
            let engine = InProcessHelper(helper).engine(helperWatchdog: InProcessHelper.hangGuard)
            let fit = Task {
                try await engine.fitPDF(
                    input: input, output: output, under: 1_000_000, quality: .balanced, metadata: MetadataPolicy(),
                    shrinkSigned: false
                )
            }
            try await Self.eventually { helper.pdfFits.count == 1 }

            fit.cancel()
            await #expect(throws: EngineFailure.cancelled) { try await fit.value }
            try await Self.eventually { helper.cancels.count == 1 }
            #expect(helper.cancels == helper.pdfFits)
        }
    }

    /// A video shrink or a Remove audio (#133) that the helper reports as cancelled fails as
    /// cancelled, not as rejected, even when the calling task was not cancelled.
    @Test func aVideoShrinkOrRemoveAudioTheHelperReportsCancelledFailsAsCancelled() async throws {
        try await Self.withVideoHandles { input, output in
            let engine = InProcessHelper(AnswersWhenCancelled(holdsVideos: false)).engine(
                helperWatchdog: InProcessHelper.hangGuard
            )

            await #expect(throws: EngineFailure.cancelled) {
                try await engine.shrinkVideo(
                    input: input, output: output, type: .mov, quality: .balanced, metadata: MetadataPolicy()
                )
            }
            await #expect(throws: EngineFailure.cancelled) {
                try await engine.removeAudio(input: input, output: output, type: .mov, metadata: MetadataPolicy())
            }
        }
    }

    /// Handles to an empty MOV to read and an empty one to write, in a folder deleted after.
    static func withVideoHandles(_ body: (FileHandle, FileHandle) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "video-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (inputURL, outputURL) = (folder.appending(path: "in.mov"), folder.appending(path: "out.mov"))
        try Data().write(to: inputURL)
        try Data().write(to: outputURL)
        let input = try FileHandle(forReadingFrom: inputURL)
        let output = try FileHandle(forUpdating: outputURL)
        defer {
            try? input.close()
            try? output.close()
        }
        try await body(input, output)
    }

    /// A Convert to GIF (#126) that the helper reports as cancelled fails as cancelled, not as
    /// rejected, even when the calling task was not cancelled.
    @Test func aGIFTheHelperReportsCancelledFailsAsCancelled() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "gif-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (inputURL, outputURL) = (folder.appending(path: "in.mov"), folder.appending(path: "out.gif"))
        try Data().write(to: inputURL)
        try Data().write(to: outputURL)
        let input = try FileHandle(forReadingFrom: inputURL)
        let output = try FileHandle(forUpdating: outputURL)
        let engine = InProcessHelper(AnswersWhenCancelled()).engine(helperWatchdog: InProcessHelper.hangGuard)

        await #expect(throws: EngineFailure.cancelled) {
            try await engine.convertVideoToGIF(input: input, output: output, type: .mov, quality: .balanced)
        }
    }

    /// A Convert to WebM (#130) that the helper reports as cancelled fails as cancelled, as a
    /// Convert to GIF does. The request carries the wait for the video, `webmTimeout(for:)`.
    @Test func aWebMTheHelperReportsCancelledFailsAsCancelled() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "webm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (inputURL, outputURL) = (folder.appending(path: "in.mov"), folder.appending(path: "out.webm"))
        try Data().write(to: inputURL)
        try Data().write(to: outputURL)
        let input = try FileHandle(forReadingFrom: inputURL)
        let output = try FileHandle(forUpdating: outputURL)
        let helper = AnswersWhenCancelled()
        let engine = InProcessHelper(helper).engine(helperWatchdog: InProcessHelper.hangGuard)
        let facts = VideoFacts(duration: 7_200, isHDR: false, width: 1920, height: 1080)

        await #expect(throws: EngineFailure.cancelled) {
            try await engine.convertVideoToWebM(
                input: input, output: output, type: .mov, quality: .balanced, facts: facts
            )
        }
        // The helper gets the wait that grows with the video, for its watchdog to follow.
        #expect(helper.webmWaits == [DecoderHelper.webmTimeout(for: facts)])
    }

    /// The helper's watchdog for a Convert to WebM (#130) it decoded is the request's, a second
    /// past the wait that grows with the video, not the video shrink's
    /// `videoWatchdogTimeout`; a Convert to GIF's request keeps the video shrink's.
    @Test func theHelpersWatchdogForADecodedWebMIsTheRequests() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "webm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (inputURL, outputURL) = (folder.appending(path: "in.mov"), folder.appending(path: "out.webm"))
        try Data().write(to: inputURL)
        try Data().write(to: outputURL)
        let input = try FileHandle(forReadingFrom: inputURL)
        let output = try FileHandle(forUpdating: outputURL)
        let helper = AnswersWhenCancelled()
        let engine = InProcessHelper(helper).engine(helperWatchdog: InProcessHelper.hangGuard)
        let facts = VideoFacts(duration: 7_200, isHDR: false, width: 1920, height: 1080)
        _ = try? await engine.convertVideoToWebM(input: input, output: output, type: .mov, quality: .balanced, facts: facts)

        let decoded = try #require(helper.webmRequests.first)
        #expect(DecoderService.watchdog(for: decoded) == DecoderHelper.webmTimeout(for: facts) + .seconds(1))
        #expect(DecoderService.watchdog(for: decoded) > DecoderHelper.videoWatchdogTimeout)
        let gif = VideoConvertRequest(input: input, output: output, type: .mov, quality: .balanced)
        #expect(DecoderService.watchdog(for: gif) == DecoderHelper.videoWatchdogTimeout)
    }
}

/// Stands in for the helper process, which serves every connection: a conversion stalls for
/// `stall`, anything else answers at once. Records each request that reaches it on another
/// connection while a stalled conversion is still running, which in the real helper would queue
/// behind that work or die by its watchdog.
final class BusyHelper: NSObject, DecoderXPC, @unchecked Sendable {
    private let lock = NSLock()
    private let stall: Duration
    private var stalling: [ObjectIdentifier: Int] = [:]
    private var collided = 0
    var collisions: Int { lock.withLock { collided } }

    init(stall: Duration) {
        self.stall = stall
    }

    private func arrive() -> ObjectIdentifier {
        let connection = ObjectIdentifier(NSXPCConnection.current()!)
        lock.withLock {
            if stalling.contains(where: { $0.key != connection && $0.value > 0 }) { collided += 1 }
        }
        return connection
    }

    func convert(
        _ image: Data, id: UUID, format: String, quality: String, budgetMilliseconds: Int, removeLocation: Bool, keepOtherMetadata: Bool, encoders: Int,
        reply: @escaping @Sendable (Data?, String?, String?) -> Void
    ) {
        let connection = arrive()
        lock.withLock { stalling[connection, default: 0] += 1 }
        let (seconds, attoseconds) = stall.components
        DispatchQueue.global().asyncAfter(deadline: .now() + Double(seconds) + Double(attoseconds) / 1e18) {
            self.lock.withLock { self.stalling[connection, default: 1] -= 1 }
            reply(image, nil, nil)
        }
    }

    func optimize(
        _ image: Data, id: UUID, quality: String, budgetMilliseconds: Int, removeLocation: Bool, keepOtherMetadata: Bool,
        encoders: Int,
        reply: @escaping @Sendable (Data?, Bool, NSNumber?, String?, String?) -> Void
    ) {
        _ = arrive()
        reply(nil, false, nil, UnchangedReason.alreadyOptimal.rawValue, nil)
    }

    /// Fit under (#121) is not part of what this fake helper tests.
    func fitUnder(
        _ image: Data, id: UUID, maxBytes: Int, format: String, quality: String, removeLocation: Bool,
        keepOtherMetadata: Bool, encoders: Int,
        reply: @escaping @Sendable (Data?, Bool, String?, String?) -> Void
    ) {
        reply(nil, false, nil, "not in this fake")
    }

    func cancelOptimize(id: UUID, reply: @escaping @Sendable () -> Void) {
        reply()
    }

    func optimizeFast(
        _ image: Data, removeLocation: Bool, keepOtherMetadata: Bool, encoders: Int,
        reply: @escaping @Sendable (Data?, Bool, NSNumber?, String?, String?) -> Void
    ) {
        _ = arrive()
        reply(nil, false, nil, UnchangedReason.alreadyOptimal.rawValue, nil)
    }

    func downscale(
        _ image: Data, cropX: Int, cropY: Int, cropWidth: Int, cropHeight: Int, percent: Int, longestSide: Int,
        quality: String, budgetMilliseconds: Int, removeLocation: Bool, keepOtherMetadata: Bool, encoders: Int,
        reply: @escaping @Sendable (Data?, Int, Int, Bool, String?) -> Void
    ) {
        reply(nil, 0, 0, false, "unused")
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

    func decode(_ image: Data, reply: @escaping @Sendable (Data?, Int, Int, String?) -> Void) {
        _ = arrive()
        reply(nil, 0, 0, "unused")
    }

    func exitIfIdle() {}

    #if DEBUG
    func crashForTesting(reply: @escaping @Sendable () -> Void) {}
    func stallForTesting(seconds: Double, reply: @escaping @Sendable () -> Void) {}
    func processIDForTesting(reply: @escaping @Sendable (Int32) -> Void) {}
    func stallsInProgressForTesting(reply: @escaping @Sendable (Int) -> Void) {}
    func compressionsRunningForTesting(reply: @escaping @Sendable (Int) -> Void) {}
    #endif
}

extension XPCEngineTests {
    /// Conversions and optimizations run at once in the app (#7). Conversions here outlast the
    /// timeout, so their connections keep being retired while other requests start. With many
    /// requests waiting for the same stuck helper, some resume only after the first to resume has
    /// opened a new connection and got stuck again; they must wait again, not open another.
    @Test func noRequestReachesTheHelperWhileARetiredRequestStillRunsThere() async {
        let helper = BusyHelper(stall: .milliseconds(20))
        let engine = InProcessHelper(helper).engine(timeout: .milliseconds(1), helperWatchdog: InProcessHelper.hangGuard)

        await withTaskGroup(of: Void.self) { group in
            for worker in 0..<400 {
                group.addTask {
                    for round in 0..<4 {
                        if (worker + round) % 3 == 0 {
                            _ = try? await engine.convert(Fixture.minimal, to: .png, quality: .balanced, metadata: MetadataPolicy())
                        } else {
                            _ = try? await engine.optimize(Fixture.minimal, quality: .balanced, metadata: MetadataPolicy(), budget: DecoderHelper.optimizerBudget)
                        }
                    }
                }
            }
        }

        #expect(helper.collisions == 0)
    }
}

/// A helper that records its requests and `exitIfIdle`, and on `exitIfIdle` ends its
/// connections, as the helper's exit does, once the test calls `exit()` (#75).
final class IdleExitHelper: NSObject, DecoderXPC, NSXPCListenerDelegate, @unchecked Sendable {
    private let listener = NSXPCListener.anonymous()
    private let lock = NSLock()
    private var connections: [NSXPCConnection] = []
    private var requests = 0
    private var exitsAsked = 0
    /// The connection `exitIfIdle` came on, and the requests that came on it after that.
    private var exiting: NSXPCConnection?
    private var requestsToTheExitingHelper = 0
    /// Holds decode replies while true.
    private var holding = false
    private var held: [@Sendable () -> Void] = []

    var requestCount: Int { lock.withLock { requests } }
    var exitsAskedCount: Int { lock.withLock { exitsAsked } }
    var requestsToTheExitingHelperCount: Int { lock.withLock { requestsToTheExitingHelper } }

    override init() {
        super.init()
        listener.delegate = self
        listener.resume()
    }

    func engine(clock: TestClock, timeout: Duration = InProcessHelper.hangGuard) -> XPCEngine {
        XPCEngine(timeout: timeout, helperWatchdog: InProcessHelper.hangGuard, idleTimeout: .seconds(300), idleClock: clock) {
            NSXPCConnection(listenerEndpoint: self.listener.endpoint)
        }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: DecoderXPC.self)
        connection.exportedObject = self
        lock.withLock { connections.append(connection) }
        connection.resume()
        return true
    }

    func hold() { lock.withLock { holding = true } }

    func releaseHeld() {
        let replies = lock.withLock {
            holding = false
            defer { held = [] }
            return held
        }
        replies.forEach { $0() }
    }

    /// Ends every connection open now, as the helper process's exit would.
    func exit() {
        let open = lock.withLock {
            defer { connections = [] }
            return connections
        }
        open.forEach { $0.invalidate() }
    }

    func exitIfIdle() {
        let connection = NSXPCConnection.current()
        lock.withLock {
            exitsAsked += 1
            exiting = connection
        }
    }

    func downscale(
        _ image: Data, cropX: Int, cropY: Int, cropWidth: Int, cropHeight: Int, percent: Int, longestSide: Int,
        quality: String, budgetMilliseconds: Int, removeLocation: Bool, keepOtherMetadata: Bool, encoders: Int,
        reply: @escaping @Sendable (Data?, Int, Int, Bool, String?) -> Void
    ) {
        reply(nil, 0, 0, false, "unused")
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

    func decode(_ image: Data, reply: @escaping @Sendable (Data?, Int, Int, String?) -> Void) {
        let answer: @Sendable () -> Void = { reply(Data(count: 4), 1, 1, nil) }
        let connection = NSXPCConnection.current()
        let hold = lock.withLock {
            requests += 1
            if let exiting, exiting === connection { requestsToTheExitingHelper += 1 }
            if holding { held.append(answer) }
            return holding
        }
        if !hold { answer() }
    }

    func optimize(
        _ image: Data, id: UUID, quality: String, budgetMilliseconds: Int, removeLocation: Bool, keepOtherMetadata: Bool,
        encoders: Int,
        reply: @escaping @Sendable (Data?, Bool, NSNumber?, String?, String?) -> Void
    ) {}
    /// Fit under (#121) is not part of what this fake helper tests.
    func fitUnder(
        _ image: Data, id: UUID, maxBytes: Int, format: String, quality: String, removeLocation: Bool,
        keepOtherMetadata: Bool, encoders: Int,
        reply: @escaping @Sendable (Data?, Bool, String?, String?) -> Void
    ) {
        reply(nil, false, nil, "not in this fake")
    }

    func cancelOptimize(id: UUID, reply: @escaping @Sendable () -> Void) { reply() }
    func optimizeFast(
        _ image: Data, removeLocation: Bool, keepOtherMetadata: Bool, encoders: Int,
        reply: @escaping @Sendable (Data?, Bool, NSNumber?, String?, String?) -> Void
    ) {}
    func convert(
        _ image: Data, id: UUID, format: String, quality: String, budgetMilliseconds: Int, removeLocation: Bool, keepOtherMetadata: Bool, encoders: Int,
        reply: @escaping @Sendable (Data?, String?, String?) -> Void
    ) {}

    #if DEBUG
    func crashForTesting(reply: @escaping @Sendable () -> Void) {}
    func stallForTesting(seconds: Double, reply: @escaping @Sendable () -> Void) {}
    func processIDForTesting(reply: @escaping @Sendable (Int32) -> Void) {}
    func stallsInProgressForTesting(reply: @escaping @Sendable (Int) -> Void) {}
    func compressionsRunningForTesting(reply: @escaping @Sendable (Int) -> Void) {}
    #endif
}

/// The engine asks an idle helper to exit, and never races that exit (#75).
@Suite struct XPCEngineIdleExitTests {
    /// Gives a countdown that should not fire a moment to fire anyway, so a wrong ask shows.
    static func settle() async throws { try await Task.sleep(for: .milliseconds(50)) }

    @Test func theEngineAsksTheHelperToExitFiveMinutesAfterTheLastReply() async throws {
        let (helper, clock) = (IdleExitHelper(), TestClock())
        let engine = helper.engine(clock: clock)
        _ = try await engine.decode(Fixture.minimal)
        await clock.untilSomethingSleeps()

        clock.advance(by: .seconds(299))
        try await Self.settle()
        #expect(helper.exitsAskedCount == 0)

        clock.advance(by: .seconds(1))
        try await XPCEngineTests.eventually { helper.exitsAskedCount == 1 }
    }

    @Test func noExitIsAskedWhileARequestIsInFlight() async throws {
        let (helper, clock) = (IdleExitHelper(), TestClock())
        let engine = helper.engine(clock: clock)
        helper.hold()
        let request = Task { try await engine.decode(Fixture.minimal) }
        try await XPCEngineTests.eventually { helper.requestCount == 1 }

        clock.advance(by: .seconds(600))
        try await Self.settle()
        #expect(helper.exitsAskedCount == 0)

        helper.releaseHeld()
        _ = try await request.value
        await clock.untilSomethingSleeps()
        clock.advance(by: .seconds(300))
        try await XPCEngineTests.eventually { helper.exitsAskedCount == 1 }
    }

    /// A request four minutes in starts the five minutes again from its reply.
    @Test func aRequestBeforeTheTimeoutStartsTheCountdownAgain() async throws {
        let (helper, clock) = (IdleExitHelper(), TestClock())
        let engine = helper.engine(clock: clock)
        _ = try await engine.decode(Fixture.minimal)
        await clock.untilSomethingSleeps()
        clock.advance(by: .seconds(240))

        _ = try await engine.decode(Fixture.minimal)
        await clock.untilSomethingSleeps()
        clock.advance(by: .seconds(240))
        try await Self.settle()
        #expect(helper.exitsAskedCount == 0)

        clock.advance(by: .seconds(60))
        try await XPCEngineTests.eventually { helper.exitsAskedCount == 1 }
    }

    /// Two requests at once: the countdown starts only when the second is answered too.
    @Test func overlappingRequestsStartTheCountdownOnlyWhenTheLastIsAnswered() async throws {
        let (helper, clock) = (IdleExitHelper(), TestClock())
        let engine = helper.engine(clock: clock)
        helper.hold()
        let first = Task { try await engine.decode(Fixture.minimal) }
        try await XPCEngineTests.eventually { helper.requestCount == 1 }
        helper.releaseHeld()
        _ = try await first.value
        helper.hold()
        let second = Task { try await engine.decode(Fixture.minimal) }
        try await XPCEngineTests.eventually { helper.requestCount == 2 }
        clock.advance(by: .seconds(600))
        try await Self.settle()
        #expect(helper.exitsAskedCount == 0)

        helper.releaseHeld()
        _ = try await second.value
        await clock.untilSomethingSleeps()
        clock.advance(by: .seconds(300))
        try await XPCEngineTests.eventually { helper.exitsAskedCount == 1 }
    }

    /// A request made while the helper exits waits until it is gone, then gets a fresh helper
    /// and succeeds: it never reaches the exiting helper, so it cannot die with it.
    @Test func aRequestDuringTheExitWaitsForItAndSucceedsOnAFreshHelper() async throws {
        let (helper, clock) = (IdleExitHelper(), TestClock())
        let engine = helper.engine(clock: clock)
        _ = try await engine.decode(Fixture.minimal)
        await clock.untilSomethingSleeps()
        clock.advance(by: .seconds(300))
        try await XPCEngineTests.eventually { helper.exitsAskedCount == 1 }

        let request = Task { try await engine.decode(Fixture.minimal) }
        try await Self.settle()
        #expect(helper.requestCount == 1)

        helper.exit()
        let image = try await request.value
        #expect(image.width == 1)
        #expect(helper.requestCount == 2)
        #expect(helper.requestsToTheExitingHelperCount == 0)
    }

    /// The last request timed out or was cancelled, and its helper answered it later: the
    /// helper is free again, so it is asked to exit five minutes after that answer.
    static func anIdleHelperIsAskedToExitAfterTheLastRequestFailed(cancelled: Bool) async throws {
        let (helper, clock) = (IdleExitHelper(), TestClock())
        let engine = helper.engine(clock: clock, timeout: cancelled ? InProcessHelper.hangGuard : .milliseconds(50))
        helper.hold()
        let request = Task { try await engine.decode(Fixture.minimal) }
        try await XPCEngineTests.eventually { helper.requestCount == 1 }
        if cancelled { request.cancel() }
        await #expect(throws: cancelled ? EngineFailure.cancelled : EngineFailure.timedOut) {
            try await request.value
        }

        helper.releaseHeld()
        await clock.untilSomethingSleeps()
        clock.advance(by: .seconds(300))
        try await XPCEngineTests.eventually { helper.exitsAskedCount == 1 }
    }

    @Test func anIdleHelperIsAskedToExitAfterTheLastRequestWasCancelled() async throws {
        try await Self.anIdleHelperIsAskedToExitAfterTheLastRequestFailed(cancelled: true)
    }

    /// A helper that stays after the ask, because another engine's request reached it first,
    /// is used again after `idleExitWait`, and asked again five minutes after the next answer.
    @Test func aHelperThatStaysIsUsedAgainAndAskedAgain() async throws {
        let (helper, clock) = (IdleExitHelper(), TestClock())
        let engine = helper.engine(clock: clock)
        _ = try await engine.decode(Fixture.minimal)
        await clock.untilSomethingSleeps()
        clock.advance(by: .seconds(300))
        try await XPCEngineTests.eventually { helper.exitsAskedCount == 1 }

        await clock.untilSomethingSleeps()
        clock.advance(by: XPCEngine.idleExitWait)
        // Sent to the helper that stayed, on the same connection.
        let image = try await engine.decode(Fixture.minimal)
        #expect(image.width == 1)
        #expect(helper.requestsToTheExitingHelperCount == 1)

        await clock.untilSomethingSleeps()
        clock.advance(by: .seconds(300))
        try await XPCEngineTests.eventually { helper.exitsAskedCount == 2 }
    }
}

/// The idle-exit tests that depend on a timeout: the request must still be in flight when the
/// helper receives it, before its 50 ms timeout ends it (#206).
@Suite struct XPCEngineIdleExitTimingTests {
    @Test func anIdleHelperIsAskedToExitAfterTheLastRequestTimedOut() async throws {
        try await XPCEngineIdleExitTests.anIdleHelperIsAskedToExitAfterTheLastRequestFailed(cancelled: false)
    }
}
