import Foundation
import ImageIO
import ScrunchCore
import ScrunchDecoderProtocol
import ScrunchEngine
import Testing
import UniformTypeIdentifiers

/// Runs inside Scrunch.app against the real decoder helper, in its own sandboxed process.
@Suite(.serialized) struct DecoderHelperTests {
    static let resources = Bundle(for: BundleToken.self).resourceURL!
    final class BundleToken {}

    let engine = XPCEngine()

    /// For a request right after a helper was retired, crashed or left busy: it may wait for a
    /// fresh helper to launch, which on a busy Mac can take longer than the default timeout.
    /// Still far under the 60 s stall the tests use, so a request held up by it would fail.
    static func patientEngine() -> XPCEngine { XPCEngine(timeout: .seconds(30)) }

    static func resource(_ folder: String, _ name: String) throws -> Data {
        try Data(contentsOf: resources.appending(components: folder, name))
    }

    /// Expects `body` to fail, and not by timing out: an input that hangs the helper fails as
    /// `.timedOut`. That the timeout itself ends a request in time is a timing test
    /// (`DecoderHelperTimingTests`).
    func expectRejected<T>(_ what: String, _ body: () async throws -> T) async {
        let failure = await failure(of: body)
        #expect(failure != nil && failure != .timedOut, "\(what): \(String(describing: failure))")
    }

    @Test func aValidPNGDecodesInTheHelper() async throws {
        let image = try await engine.decode(try Self.resource("Fixtures", "compressible.png"))
        #expect(image.width == 64 && image.height == 64 && image.rgba.count == 64 * 64 * 4)
    }

    @Test func aJPEGShrinksInTheHelperAndStaysAJPEG() async throws {
        let input = try Self.resource("Fixtures", "photo.jpg")

        guard case let .changed(output, _, _) = try await engine.optimize(input, quality: .smallest, metadata: ScrunchDecoderProtocol.MetadataPolicy(), budget: DecoderHelper.optimizerBudget) else {
            Issue.record("expected a smaller JPEG")
            return
        }

        #expect(output.count < input.count)
        #expect(output.starts(with: [0xFF, 0xD8, 0xFF]))
        let image = try await engine.decode(output)
        #expect(image.width == 256 && image.height == 192)
    }

    /// A WAV becomes an MP3 and a FLAC an AAC file in the sandboxed helper (#139), which decodes
    /// them from a temporary file in its own container.
    @Test(arguments: [("song.wav", ScrunchDecoderProtocol.ImageType.mp3), ("song.flac", .m4a)])
    func aSoundShrinksInTheSandboxedHelper(_ name: String, _ target: ScrunchDecoderProtocol.ImageType) async throws {
        let input = try Self.resource("Fixtures", name)

        let output = try await engine.convert(
            input, to: target, quality: .balanced, metadata: ScrunchDecoderProtocol.MetadataPolicy(), budget: nil,
            encoders: EncoderSwitches()
        )

        #expect(output.count < input.count)
        // An ID3 tag before the MP3 frames; an MPEG-4 file type box for the M4A.
        #expect(target == .mp3 ? output.starts(with: Array("ID3".utf8)) : output.dropFirst(4).starts(with: Array("ftyp".utf8)))
    }

    @Test(arguments: ["truncated.png", "huge-header-100000x100000.png", "truncated.jpg", "huge-header-60000x60000.jpg"])
    func malformedAndHugeInputsAreRejected(_ name: String) async throws {
        let input = try Self.resource("untrusted_input", name)
        await expectRejected("decode \(name)") { try await engine.decode(input) }
        await expectRejected("optimize \(name)") {
            try await engine.optimize(input, quality: .balanced, metadata: ScrunchDecoderProtocol.MetadataPolicy(), budget: DecoderHelper.optimizerBudget)
        }
    }

    @Test func garbageAndEmptyInputsAreRejected() async {
        for input in [Data(), Data("not an image".utf8), Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])] {
            await expectRejected("decode \(input.count) bytes") { try await engine.decode(input) }
        }
    }

    /// Sends the next request once the crashed helper's process is gone. The request that
    /// crashed it can fail before then, while the crash is still being reported, and a request
    /// sent then can reach the dying helper and fail as well (#30).
    @Test func aCrashedHelperFailsTheRequestAndTheNextRequestGetsAFreshHelper() async throws {
        let engine = Self.patientEngine()
        let crashed = try await engine.helperProcessIDForTesting()

        let crash = await failure(of: { try await engine.crashHelperForTesting() })
        guard case .helperFailed? = crash else {
            Issue.record("expected .helperFailed, got \(String(describing: crash))")
            return
        }
        let giveUp = ContinuousClock.now + .seconds(30)
        while Self.processExists(crashed) {
            try #require(ContinuousClock.now < giveUp, "the crashed helper never exited")
            try await Task.sleep(for: .milliseconds(10))
        }

        let image = try await engine.decode(try Self.resource("Fixtures", "minimal.png"))
        #expect(image.width == 1)
        #expect(try await engine.helperProcessIDForTesting() != crashed)
    }

    /// The engine asks the helper to exit after its idle timeout, shortened here, and the next
    /// request launches a fresh helper and succeeds (#75).
    @Test func anIdleHelperExitsAndTheNextRequestGetsAFreshHelper() async throws {
        let engine = XPCEngine(timeout: .seconds(30), idleTimeout: .milliseconds(200))
        let idle = try await engine.helperProcessIDForTesting()

        let giveUp = ContinuousClock.now + .seconds(30)
        while Self.processExists(idle) {
            try #require(ContinuousClock.now < giveUp, "the idle helper never exited")
            try await Task.sleep(for: .milliseconds(10))
        }

        let input = try Self.resource("Fixtures", "compressible.png")
        _ = try await engine.optimizeFast(input, metadata: ScrunchDecoderProtocol.MetadataPolicy())
        #expect(try await engine.helperProcessIDForTesting() != idle)
    }

    /// Whether a process with this ID exists, a zombie not yet reaped included.
    static func processExists(_ pid: Int32) -> Bool {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0 else { return true }
        return size > 0
    }

    /// Stalls the helper until the request times out, then sends the next request. Returns how
    /// long the stalled request took, and how long the next one waited.
    func stallUntilTimeout() async throws -> (stalled: Duration, next: Duration) {
        let stuckHelper = try await engine.helperProcessIDForTesting()

        let start = ContinuousClock.now
        let stall = await failure(of: { try await engine.stallHelperForTesting(seconds: 60) })
        let stalled = ContinuousClock.now - start
        #expect(stall == .timedOut)

        let next = ContinuousClock.now
        let image = try await engine.decode(try Self.resource("Fixtures", "minimal.png"))
        let waited = ContinuousClock.now - next
        #expect(image.width == 1)
        #expect(try await engine.helperProcessIDForTesting() != stuckHelper)
        print("After a timeout, the next request took \(waited) and reached a new helper process")
        return (stalled, waited)
    }

    @Test func aCancelledRequestNeitherHoldsUpNorFailsTheNext() async throws {
        let engine = Self.patientEngine()
        let task = Task { try await engine.stallHelperForTesting(seconds: 60) }
        // Cancel only once the helper is blocked in the stall. Asked on a second connection to
        // the same helper process, since the first one queues behind the stall.
        let observer = XPCEngine()
        let giveUp = ContinuousClock.now + .seconds(5)
        while try await observer.helperStallsInProgressForTesting() == 0 {
            try #require(ContinuousClock.now < giveUp, "the stall never started")
            try await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
        #expect(await failure(of: { try await task.value }) == .cancelled)

        // Without retiring the cancelled request's helper, this request would queue behind the
        // stall and fail when the helper's watchdog ends it.
        let next = ContinuousClock.now
        let image = try await engine.decode(try Self.resource("Fixtures", "minimal.png"))
        #expect(image.width == 1)
        print("After a cancelled stall, the next request took \(ContinuousClock.now - next)")
    }

    /// A new copy or the user's Cancel ends the second tier; the next copy's first tier must not
    /// wait until the cancelled search ends (#28). The search has no budget, as in the app
    /// (#172). Cancels a search of `png` at `quality` on `engine` 200 ms in. Returns how long the
    /// next request took.
    func cancelASearchThenRequest(
        _ png: Data, quality: QualityPreset = .smallest, on engine: XPCEngine
    ) async throws -> Duration {
        let next = try Self.resource("Fixtures", "compressible.png")
        let helper = try await engine.helperProcessIDForTesting()
        let task = Task { try await engine.optimize(png, quality: quality, metadata: ScrunchDecoderProtocol.MetadataPolicy(), budget: nil) }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        #expect(await failure(of: { try await task.value }) == .cancelled)

        let start = ContinuousClock.now
        _ = try await engine.optimizeFast(next, metadata: ScrunchDecoderProtocol.MetadataPolicy())
        let waited = ContinuousClock.now - start
        // The helper went idle; it was not ended and relaunched.
        #expect(try await engine.helperProcessIDForTesting() == helper)
        print("After a cancelled search, the next request took \(waited)")
        return waited
    }

    /// A 12 MP PNG of noise at Lossless: one oxipng compression takes over a second, so the
    /// search is still running when the cancel lands, however late.
    @Test func aCancelledSearchEndsInTheHelperWithoutEndingTheHelper() async throws {
        _ = try await cancelASearchThenRequest(Self.noisyPNG(width: 4000, height: 3000), quality: .lossless, on: Self.patientEngine())
        try await untilCompressionsEnd(waitingUpTo: .seconds(60))
    }

    /// The user's Cancel during a long conversion, as a large image to AVIF with no budget
    /// (#207): the helper answers it at once while the conversion runs on, and the next request
    /// reaches the same helper. Cancels a conversion of `png` 200 ms in. Returns how long the
    /// next request took.
    func cancelAConversionThenRequest(_ png: Data, on engine: XPCEngine) async throws -> Duration {
        let next = try Self.resource("Fixtures", "compressible.png")
        let helper = try await engine.helperProcessIDForTesting()
        let task = Task {
            try await engine.convert(
                png, to: .avif, quality: .balanced, metadata: ScrunchDecoderProtocol.MetadataPolicy(), budget: nil,
                encoders: EncoderSwitches()
            )
        }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        #expect(await failure(of: { try await task.value }) == .cancelled)

        let start = ContinuousClock.now
        _ = try await engine.optimizeFast(next, metadata: ScrunchDecoderProtocol.MetadataPolicy())
        let waited = ContinuousClock.now - start
        #expect(try await engine.helperProcessIDForTesting() == helper)
        print("After a cancelled conversion, the next request took \(waited)")
        return waited
    }

    @Test func aCancelledConversionEndsInTheHelperWithoutEndingTheHelper() async throws {
        _ = try await cancelAConversionThenRequest(Self.noisyPNG(width: 4000, height: 3000), on: Self.patientEngine())
    }

    /// ADR-0002: the first result is on the clipboard within 150 ms of the copy.
    static let firstResultBudget: Duration = .milliseconds(150)

    /// Starts a second-tier search that spends over a second in one oxipng compression, and
    /// returns once that compression runs: Lossless runs oxipng alone, and on a 12 MP PNG of
    /// noise one compression takes about 1.2 s on an M3 Pro. The search has no budget, as in the
    /// app (#172). Watched on a second connection to the same helper process, since the search's
    /// own connection is busy.
    func searchInOxipng(
        _ quality: QualityPreset = .lossless, waitingUpTo wait: Duration = .seconds(5)
    ) async throws -> Task<OptimizeOutcome, any Error> {
        let png = try Self.noisyPNG(width: 4000, height: 3000)
        let observer = XPCEngine()
        #expect(try await observer.helperCompressionsRunningForTesting() == 0)
        let task = Task { try await engine.optimize(png, quality: quality, metadata: ScrunchDecoderProtocol.MetadataPolicy(), budget: nil) }
        let giveUp = ContinuousClock.now + wait
        while try await observer.helperCompressionsRunningForTesting() == 0 {
            try #require(ContinuousClock.now < giveUp, "the search never reached oxipng")
            try await Task.sleep(for: .milliseconds(5))
        }
        return task
    }

    /// Waits until no compression of a cancelled search runs any more in the helper, so the
    /// next test starts with an idle helper.
    func untilCompressionsEnd(waitingUpTo wait: Duration = .seconds(5)) async throws {
        let giveUp = ContinuousClock.now + wait
        while try await engine.helperCompressionsRunningForTesting() > 0 {
            try #require(ContinuousClock.now < giveUp, "the cancelled compression never ended")
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// The helper answers a cancel that arrives while oxipng compresses, though the compression
    /// runs on (#42). Returns how long the answer took: the reply, not the end of the search.
    /// `wait` bounds the waits for the compression to start and to end.
    func cancelWhileOxipngCompresses(waitingUpTo wait: Duration = .seconds(5)) async throws -> Duration {
        let helper = try await engine.helperProcessIDForTesting()
        let task = try await searchInOxipng(waitingUpTo: wait)

        let cancelled = ContinuousClock.now
        task.cancel()
        #expect(await failure(of: { try await task.value }) == .cancelled)
        // The engine sends this only once the helper has answered the cancelled search.
        _ = try await engine.helperProcessIDForTesting()
        let answered = ContinuousClock.now - cancelled
        #expect(try await engine.helperProcessIDForTesting() == helper)
        print("A cancel during oxipng was answered after \(answered)")
        try await untilCompressionsEnd(waitingUpTo: wait)
        return answered
    }

    /// The cancel lands during a compression that takes over a second, so the search is still
    /// running; the waits are long enough that the machine's speed does not matter. How soon the
    /// answer comes is a timing test.
    @Test func aCancelWhileOxipngCompressesFailsAsCancelledWithoutEndingTheHelper() async throws {
        _ = try await cancelWhileOxipngCompresses(waitingUpTo: .seconds(60))
    }

    /// The engine's budget covers validation and the search, and may overrun by the one step it
    /// cannot interrupt; the helper's watchdog allows for both. Noise is the worst case for every
    /// step, and 6016 × 3384 (a 6K display) is the largest screenshot a Mac makes.
    /// Returns how long each request took, by name.
    func optimizeALargeNoisyPNG() async throws -> [(String, Duration)] {
        let png = try Self.noisyPNG(width: 6016, height: 3384)
        let helper = try await engine.helperProcessIDForTesting()
        var took: [(String, Duration)] = []

        func measure(_ name: String, _ body: () async throws -> Void) async throws {
            let start = ContinuousClock.now
            try await body()
            let elapsed = ContinuousClock.now - start
            took.append((name, elapsed))
            print("6016x3384 noisy PNG (\(png.count) bytes), \(name): \(elapsed)")
        }
        for quality in QualityPreset.allCases {
            try await measure("optimize \(quality)") { _ = try await engine.optimize(png, quality: quality, metadata: ScrunchDecoderProtocol.MetadataPolicy(), budget: DecoderHelper.optimizerBudget) }
            try await measure("convert to JPEG \(quality)") { _ = try await engine.convert(png, to: .jpeg, quality: quality, metadata: ScrunchDecoderProtocol.MetadataPolicy()) }
        }
        try await measure("decode") { _ = try await engine.decode(png) }

        #expect(try await engine.helperProcessIDForTesting() == helper)
        return took
    }

    /// The helper's watchdog allows for the longest request. That every request on a large image
    /// ends within that limit is a timing test.
    @Test func theWatchdogOutlastsTheLongestRequest() {
        #expect(DecoderHelper.watchdogTimeout > Self.requestLimit)
    }

    /// The longest a budgeted request may take: the budget plus the step the engine cannot
    /// interrupt. A search with no budget (#172) has hang guards instead.
    static let requestLimit = DecoderHelper.optimizerBudget + DecoderHelper.lastStepMargin

    /// The helper's hang guard for a search with no budget outlasts the app's, so the app
    /// reports a hang first (#172).
    @Test func theSearchWatchdogOutlastsTheSearchTimeout() {
        #expect(DecoderHelper.searchWatchdogTimeout > DecoderHelper.searchTimeout)
    }

    /// At the engine's maximum (100 MP), one uninterruptible step alone takes longer than the
    /// budget plus the margin, so the engine does not start a step whose worst-case estimate
    /// would end past its slack (#40). Every optimization that keeps all metadata returns the
    /// original, out of time; every conversion returns the fallback, the JPEG at the search's
    /// top quality. Each request ends within the limit, and the helper is never ended by its
    /// watchdog.
    /// Returns how long each request took, by name.
    func optimizeA100MegapixelNoisyPNG() async throws -> [(String, Duration)] {
        let png = try Self.noisyPNG(width: 10_000, height: 10_000)
        let helper = try await engine.helperProcessIDForTesting()
        var took: [(String, Duration)] = []

        func measure<T>(_ name: String, _ body: () async throws -> T) async throws -> T {
            let start = ContinuousClock.now
            let result = try await body()
            let elapsed = ContinuousClock.now - start
            took.append((name, elapsed))
            print("10000x10000 noisy PNG (\(png.count) bytes), \(name): \(elapsed)")
            return result
        }
        // ImageIO writes metadata the default policy removes, which would be a result in itself.
        let keepAll = ScrunchDecoderProtocol.MetadataPolicy(removeLocation: false, keepOther: true)
        var conversions: [Data] = []
        for quality in QualityPreset.allCases {
            let outcome = try await measure("optimize \(quality)") { try await engine.optimize(png, quality: quality, metadata: keepAll, budget: DecoderHelper.optimizerBudget) }
            #expect(outcome == .unchanged(.outOfTime), "optimize \(quality)")
            conversions.append(try await measure("convert to JPEG \(quality)") { try await engine.convert(png, to: .jpeg, quality: quality, metadata: ScrunchDecoderProtocol.MetadataPolicy()) })
        }
        // Lossless asks for no search, so its conversion is the fallback.
        let fallback = try await engine.convert(png, to: .jpeg, quality: .lossless, metadata: ScrunchDecoderProtocol.MetadataPolicy())
        #expect(fallback.starts(with: [0xFF, 0xD8, 0xFF]))
        for (quality, output) in zip(QualityPreset.allCases, conversions) {
            #expect(output == fallback, "convert to JPEG \(quality)")
        }

        #expect(try await engine.helperProcessIDForTesting() == helper)
        return took
    }

    /// Opaque random pixels: nothing compresses, so every engine step takes its longest.
    static func noisyPNG(width: Int, height: Int) throws -> Data {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let words = context.data!.bindMemory(to: UInt64.self, capacity: width * height / 2)
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        for i in 0..<(width * height / 2) {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            words[i] = state
        }
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return data as Data
    }

    /// Text-like rows over a flat background with a gradient strip, like a screenshot.
    static func screenshotLikePNG(width: Int, height: Int) throws -> Data {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray: 0.96, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for row in stride(from: 40, to: height - 200, by: 28) {
            for word in stride(from: 60, to: width - 300, by: 97) where (row ^ word) % 5 != 0 {
                context.setFillColor(CGColor(red: 0.1, green: 0.1, blue: CGFloat(word % 255) / 255, alpha: 1))
                context.fill(CGRect(x: word, y: row, width: 40 + (row * word) % 50, height: 14))
            }
        }
        for x in 0..<width {
            context.setFillColor(CGColor(red: CGFloat(x) / CGFloat(width), green: 0.4, blue: 0.8, alpha: 1))
            context.fill(CGRect(x: x, y: height - 150, width: 1, height: 150))
        }
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return data as Data
    }
}

/// The engine failure `body` threw, or nil when it succeeded.
private func failure<T>(of body: () async throws -> T) async -> EngineFailure? {
    do {
        _ = try await body()
        return nil
    } catch {
        return error as? EngineFailure ?? .helperFailed("unexpected error \(error)")
    }
}

/// The tests of `DecoderHelperTests` that depend on a budget or a timeout: they fail on a loaded
/// machine. A Swift timing test lives in a suite whose name ends in `TimingTests`:
/// scripts/test.sh skips those suites in the main integration run and runs them only in its
/// Timing step.
@Suite(.serialized) struct DecoderHelperTimingTests {
    let tests = DecoderHelperTests()
    var engine: XPCEngine { tests.engine }

    /// Valid seeds decode and broken ones fail; either way none times out and the helper keeps
    /// serving.
    @Test func everyFuzzCorpusInputReturnsWithinTheTimeout() async throws {
        let corpus = try FileManager.default.contentsOfDirectory(
            at: DecoderHelperTests.resources.appending(component: "untrusted_input"), includingPropertiesForKeys: nil)
        #expect(corpus.count >= 5)
        for url in corpus {
            let input = try Data(contentsOf: url)
            if case .timedOut? = await failure(of: { try await engine.decode(input) }) {
                Issue.record("\(url.lastPathComponent): decode timed out")
            }
            if case .timedOut? = await failure(of: { try await engine.optimize(input, quality: .smallest, metadata: ScrunchDecoderProtocol.MetadataPolicy(), budget: DecoderHelper.optimizerBudget) }) {
                Issue.record("\(url.lastPathComponent): optimize timed out")
            }
        }
        _ = try await engine.decode(try DecoderHelperTests.resource("Fixtures", "minimal.png"))
    }

    /// Prints how much an XPC round trip adds to decoding a typical screenshot.
    @Test func measureXPCOverheadForAScreenshot() async throws {
        let png = try DecoderHelperTests.screenshotLikePNG(width: 2880, height: 1800)
        _ = try await engine.decode(png)  // Warm up the helper.

        let runs = 10
        var inProcess: [Duration] = []
        var overXPC: [Duration] = []
        for _ in 0..<runs {
            inProcess.append(try ContinuousClock().measure { _ = try ScrunchEngine.decode(input: png) })
            overXPC.append(try await ContinuousClock().measure { _ = try await engine.decode(png) })
        }
        let tiny = try DecoderHelperTests.resource("Fixtures", "minimal.png")
        var tinyOverXPC: [Duration] = []
        for _ in 0..<runs {
            tinyOverXPC.append(try await ContinuousClock().measure { _ = try await engine.optimize(tiny, quality: .lossless, metadata: ScrunchDecoderProtocol.MetadataPolicy(), budget: DecoderHelper.optimizerBudget) })
        }
        let median = { (d: [Duration]) in d.sorted()[d.count / 2] }
        print("""
            XPC overhead, 2880x1800 screenshot PNG (\(png.count) bytes in, \(2880 * 1800 * 4) bytes RGBA out): \
            in-process decode \(median(inProcess)), over XPC \(median(overXPC)), \
            overhead \(median(overXPC) - median(inProcess)); 67-byte PNG optimize round trip \(median(tinyOverXPC))
            """)
    }

    @Test func aRequestThatRunsTooLongTimesOutInTimeAndTheNextGetsAFreshHelperSoon() async throws {
        let (stalled, next) = try await tests.stallUntilTimeout()
        #expect(stalled < XPCEngine.defaultTimeout + .seconds(1))
        // The next request waits for the stuck helper's watchdog to end it, then for launchd,
        // which relaunches a service no sooner than 10 s after its previous launch. A test
        // before this one may just have relaunched the helper, so that can add up to 10 s;
        // measured: 1.5 s when the stuck helper had run for over 10 s, 5.5 s right after a
        // relaunch.
        #expect(next < DecoderHelper.watchdogTimeout - XPCEngine.defaultTimeout + .seconds(11))
    }

    @Test func aCancelledSearchEndsInTheHelperSoTheNextRequestStartsAtOnce() async throws {
        // Measured: about 30 ms; 0.5 s when the search ran on to the end of a 1 s budget.
        let png = try DecoderHelperTests.screenshotLikePNG(width: 2880, height: 1800)
        #expect(try await tests.cancelASearchThenRequest(png, on: engine) < .milliseconds(250))
    }

    @Test func aCancelledConversionEndsInTheHelperSoTheNextRequestStartsAtOnce() async throws {
        // Measured on a 12 MP PNG of noise to AVIF: about 2 ms; 7.5 s before #207, when the next
        // request waited for the cancelled conversion to end.
        let png = try DecoderHelperTests.noisyPNG(width: 4000, height: 3000)
        #expect(try await tests.cancelAConversionThenRequest(png, on: DecoderHelperTests.patientEngine()) < .milliseconds(250))
    }

    @Test func aCancelWhileOxipngCompressesIsAnsweredWithin50Milliseconds() async throws {
        // Measured from the cancel, so it includes the cancel's own XPC connection, the
        // search's reply and this request's round trip, with no margin added: about 0.5 ms
        // (load average 7). Before #42: 0.76 s, the rest of the oxipng step.
        #expect(try await tests.cancelWhileOxipngCompresses() < .milliseconds(50))
    }

    /// The next copy's first tier meets its 150 ms while the cancelled search's oxipng
    /// compression still runs in the helper (#42). Balanced, the default, also runs the lossy
    /// search, whose cancelled work fills rayon's global pool for a while. Measured on an M3 Pro
    /// at load average 66: 65 to 92 ms. Before the fast tier had threads of its own, 3 runs in 5
    /// took 0.87 to 1.16 s.
    @Test func theNextFirstTierMeetsItsBudgetWhileACancelledCompressionRuns() async throws {
        let engine = tests.engine
        let copy = try DecoderHelperTests.screenshotLikePNG(width: 2880, height: 1800)
        let task = try await tests.searchInOxipng(.balanced)
        task.cancel()
        #expect(await failure(of: { try await task.value }) == .cancelled)

        let start = ContinuousClock.now
        _ = try await engine.optimizeFast(copy, metadata: ScrunchDecoderProtocol.MetadataPolicy())
        let firstTier = ContinuousClock.now - start
        // Else the cancelled compression did not overlap the first tier, and this tests nothing.
        #expect(try await engine.helperCompressionsRunningForTesting() > 0)
        // On a Mac much busier than that, this can run long, like the other timings here.
        #expect(firstTier < DecoderHelperTests.firstResultBudget)
        print("While a cancelled compression ran, the first tier took \(firstTier)")
        try await tests.untilCompressionsEnd()
    }

    /// A search with no budget (#172) runs to its end, past the request timeout of a budgeted
    /// request: it neither times out nor ends the helper. A 100 MP PNG of noise at Lossless
    /// takes about 14 s (release engine, M3 Pro, load average 17); Smallest takes about 190 s,
    /// the worst case the search hang guard allows for (ADR-0002).
    @Test func aSearchWithNoBudgetRunsPastTheRequestTimeoutOfABudgetedRequest() async throws {
        let png = try DecoderHelperTests.noisyPNG(width: 10_000, height: 10_000)
        let helper = try await engine.helperProcessIDForTesting()
        let keepAll = ScrunchDecoderProtocol.MetadataPolicy(removeLocation: false, keepOther: true)

        let start = ContinuousClock.now
        let outcome = try await engine.optimize(png, quality: .lossless, metadata: keepAll, budget: nil)
        let took = ContinuousClock.now - start
        print("10000x10000 noisy PNG, optimize lossless with no budget: \(took)")

        // Else the search ended within the old limit, and this tests nothing.
        #expect(took > XPCEngine.defaultTimeout)
        #expect(outcome != .unchanged(.outOfTime))
        #expect(try await engine.helperProcessIDForTesting() == helper)
    }

    /// Each request must end within the request limit, or the watchdog ends the helper.
    @Test func everyRequestOnALargeNoisyPNGEndsWithinTheBudgetPlusTheLastStep() async throws {
        for (name, took) in try await tests.optimizeALargeNoisyPNG() {
            #expect(took < DecoderHelperTests.requestLimit, "\(name)")
        }
    }

    @Test func everyRequestOnA100MegapixelNoisyPNGEndsWithinTheBudgetPlusTheLastStep() async throws {
        for (name, took) in try await tests.optimizeA100MegapixelNoisyPNG() {
            #expect(took < DecoderHelperTests.requestLimit, "\(name)")
        }
    }
}

// The app always passes the user's encoder choices (#198); these leave each at its default.
extension XPCEngine {
    func optimize(
        _ image: Data, quality: QualityPreset, metadata: ScrunchDecoderProtocol.MetadataPolicy, budget: Duration?
    ) async throws(EngineFailure) -> OptimizeOutcome {
        try await optimize(image, quality: quality, metadata: metadata, budget: budget, encoders: EncoderSwitches())
    }

    func optimizeFast(_ image: Data, metadata: ScrunchDecoderProtocol.MetadataPolicy) async throws(EngineFailure) -> OptimizeOutcome {
        try await optimizeFast(image, metadata: metadata, encoders: EncoderSwitches())
    }

    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: ScrunchDecoderProtocol.MetadataPolicy
    ) async throws(EngineFailure) -> Data {
        try await convert(
            image, to: format, quality: quality, metadata: metadata, encoders: EncoderSwitches()
        )
    }
}
