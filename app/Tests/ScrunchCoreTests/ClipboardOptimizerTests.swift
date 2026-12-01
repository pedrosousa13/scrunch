import Foundation
import Synchronization
import ScrunchCore
import Testing

actor FakePasteboard: Pasteboard {
    private(set) var image: Data?
    private(set) var imageType: ImageType
    private(set) var types: [[String]]
    private(set) var writeCount = 0
    /// Every image written, in order.
    private(set) var writes: [Data] = []
    private(set) var promise: PromisedFormats?
    private(set) var changeCount = 0
    /// Simulates another app copying this PNG right after the optimizer reads the item types.
    private var copiedByAnotherAppAfterTypes: Data?
    /// Simulates another app copying this PNG right after the optimizer reads the PNG.
    private var copiedByAnotherAppAfterRead: Data?
    /// Every type and its bytes, when the clipboard holds more than the image.
    private(set) var contents: [[PasteboardEntry]]?
    /// Runs at the start of each image write, with its promise.
    private var atWrite: @Sendable (PromisedFormats?) async -> Void = { _ in }
    /// Some type's data cannot be read, so the whole clipboard cannot be read as it is.
    private var hasUnreadableType = false

    init(png: Data?, types: [[String]] = [["public.png"]]) {
        image = png
        imageType = .png
        self.types = types
    }

    init(jpeg: Data) {
        image = jpeg
        imageType = .jpeg
        types = [["public.jpeg"]]
    }

    /// One item with these types and bytes; the image is its PNG, or else its JPEG.
    init(item: [PasteboardEntry]) {
        let image = item.first { $0.type == ImageType.png.rawValue } ?? item.first { $0.type == ImageType.jpeg.rawValue }
        self.image = image?.data
        imageType = image.map { ImageType(rawValue: $0.type)! } ?? .png
        types = [item.map(\.type)]
        contents = [item]
    }

    var png: Data? { imageType == .png ? image : nil }

    func copyAfterTypes(_ other: Data) { copiedByAnotherAppAfterTypes = other }
    func copyAfterRead(_ other: Data) { copiedByAnotherAppAfterRead = other }
    func onWrite(_ body: @escaping @Sendable (PromisedFormats?) async -> Void) { atWrite = body }

    func itemTypes() -> (types: [[String]], changeCount: Int) {
        let result = (types, changeCount)
        if let other = copiedByAnotherAppAfterTypes { copy(other) }
        return result
    }

    func readImage() -> ClipboardImage? {
        guard let image else { return nil }
        let result = ClipboardImage(data: image, type: imageType, changeCount: changeCount)
        if let other = copiedByAnotherAppAfterRead { copy(other) }
        return result
    }

    func replaceImage(_ data: Data, type: ImageType, promising: PromisedFormats?, ifChangeCountIs expected: Int) async -> Int? {
        await atWrite(promising)
        guard changeCount == expected else { return nil }
        self.promise = promising
        image = data
        imageType = type
        types = [[type.rawValue, ClipboardPolicy.markerType]]
        contents = nil
        writeCount += 1
        writes.append(data)
        changeCount += 1
        return changeCount
    }

    func makeATypeUnreadable() { hasUnreadableType = true }

    func readContents() -> PasteboardContents? {
        if hasUnreadableType { return nil }
        let items = contents ?? types.map { item in
            item.map { PasteboardEntry(type: $0, data: $0 == imageType.rawValue ? image ?? Data() : Data()) }
        }
        return PasteboardContents(items: items, changeCount: changeCount)
    }

    func writeContents(_ items: [[PasteboardEntry]], ifChangeCountIs expected: Int) -> Int? {
        guard changeCount == expected else { return nil }
        let marked = items.map { $0 + [PasteboardEntry(type: ClipboardPolicy.markerType, data: Data())] }
        contents = marked
        types = marked.map { $0.map(\.type) }
        let first = marked.first ?? []
        let image = first.first { $0.type == ImageType.png.rawValue } ?? first.first { $0.type == ImageType.jpeg.rawValue }
        self.image = image?.data
        imageType = image.map { ImageType(rawValue: $0.type)! } ?? .png
        writeCount += 1
        changeCount += 1
        return changeCount
    }

    /// Another app copies this PNG now.
    func copy(_ other: Data) {
        image = other
        imageType = .png
        contents = nil
        changeCount += 1
    }
}

/// Leaves every image as it is, for the given reason.
struct Unchanged: Engine {
    let reason: UnchangedReason

    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration
    ) async throws(EngineFailure) -> OptimizeOutcome {
        .unchanged(reason)
    }

    func optimizeFast(_ image: Data, metadata: MetadataPolicy) async throws(EngineFailure) -> OptimizeOutcome {
        .unchanged(reason)
    }

    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy
    ) async throws(EngineFailure) -> Data {
        fatalError("not used")
    }

    func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage {
        fatalError("not used")
    }
}

/// Records the quality of each request, and answers like the real engine.
actor QualitySpy: Engine {
    private(set) var qualities: [QualityPreset] = []

    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration
    ) async throws(EngineFailure) -> OptimizeOutcome {
        qualities.append(quality)
        return try await LocalEngine().optimize(image, quality: quality, metadata: metadata)
    }

    nonisolated func optimizeFast(_ image: Data, metadata: MetadataPolicy) async throws(EngineFailure) -> OptimizeOutcome {
        try await LocalEngine().optimizeFast(image, metadata: metadata)
    }

    nonisolated func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy
    ) async throws(EngineFailure) -> Data {
        fatalError("not used")
    }

    nonisolated func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage {
        fatalError("not used")
    }
}

/// Answers the fast tier and the full search with set outcomes, or fails the fast tier with
/// `fastFails`. While it answers the fast tier, runs `duringFast`, which can move a test clock.
/// Before it answers the full search, runs `beforeFinal`, which can copy something else or wait
/// to be cancelled. Records each request.
actor TwoTierEngine: Engine {
    private let fast: OptimizeOutcome
    private let fastFails: EngineFailure?
    private let final: OptimizeOutcome
    private let duringFast: @Sendable () async -> Void
    private let beforeFinal: @Sendable () async -> Void
    private(set) var fastCalls = 0
    private(set) var finalInputs: [Data] = []
    private(set) var finalBudgets: [Duration] = []
    private(set) var finalSawCancellation = false
    /// Conversions started, and those that ended cancelled.
    private(set) var conversions = 0
    private(set) var cancelledConversions = 0
    private let conversionsWaitForCancellation: Bool
    /// The metadata policy of every request: fast, final and conversions, in order.
    private(set) var metadata: [MetadataPolicy] = []

    init(
        fast: OptimizeOutcome, fastFails: EngineFailure? = nil, final: OptimizeOutcome,
        duringFast: @escaping @Sendable () async -> Void = {},
        beforeFinal: @escaping @Sendable () async -> Void = {},
        conversionsWaitForCancellation: Bool = false
    ) {
        self.conversionsWaitForCancellation = conversionsWaitForCancellation
        self.fast = fast
        self.fastFails = fastFails
        self.final = final
        self.duringFast = duringFast
        self.beforeFinal = beforeFinal
    }

    func optimizeFast(_ image: Data, metadata: MetadataPolicy) async throws(EngineFailure) -> OptimizeOutcome {
        fastCalls += 1
        self.metadata.append(metadata)
        await duringFast()
        if let fastFails { throw fastFails }
        return fast
    }

    func optimize(
        _ image: Data, quality: QualityPreset, metadata: MetadataPolicy, budget: Duration
    ) async throws(EngineFailure) -> OptimizeOutcome {
        finalInputs.append(image)
        finalBudgets.append(budget)
        self.metadata.append(metadata)
        await beforeFinal()
        if Task.isCancelled { finalSawCancellation = true }
        return final
    }

    func convert(
        _ image: Data, to format: ImageType, quality: QualityPreset, metadata: MetadataPolicy
    ) async throws(EngineFailure) -> Data {
        self.metadata.append(metadata)
        conversions += 1
        if conversionsWaitForCancellation {
            for _ in 0..<500 where !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
            if Task.isCancelled { cancelledConversions += 1 }
        }
        return image
    }

    nonisolated func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage {
        fatalError("not used")
    }
}

/// Stand-ins for engine output: PNGs only in name, of a given size.
private func pngBytes(_ count: Int) -> Data { Data(repeating: 1, count: count) }

/// Each run gets a `TestClock`, which moves only when a test moves it: on the wall clock, a
/// loaded machine could spend the 1 s budget before the final search, and the outcome would depend
/// on how fast the machine is. The same goes for the other suites that run the optimizer.
@Suite struct ClipboardOptimizerTests {
    @Test func pngIsReplacedWhenTheEngineShrinksIt() async throws {
        let pasteboard = FakePasteboard(png: Fixture.compressible)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced)

        let written = try #require(await pasteboard.png)
        #expect(written.count < Fixture.compressible.count)
        #expect(await pasteboard.writeCount == 1)
        #expect(outcome == .replaced(before: Fixture.compressible.count, after: written.count))
    }

    @Test func everyFormatIsPromisedFromTheOriginalWhenAPasteContextIsGiven() async throws {
        let pasteboard = FakePasteboard(png: Fixture.compressible)
        let context = PasteContext { nil }

        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), pasteContext: context, clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced)

        let promise = try #require(await pasteboard.promise)
        #expect(promise.copied == .png)
        #expect(promise.promisedTypes == [.png, .jpeg])
        #expect(promise.data(for: .png) == (await pasteboard.png))
        #expect(promise.original == Fixture.compressible)
        #expect(promise.data(for: .jpeg)?.starts(with: [0xFF, 0xD8, 0xFF]) == true)
    }

    @Test func nothingIsPromisedWithoutAPasteContext() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)

        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await pasteboard.writeCount == 1)
        #expect(await pasteboard.promise == nil)
    }

    @Test func pngIsLeftUntouchedWhenItDoesNotGetSmaller() async {
        let pasteboard = FakePasteboard(png: Fixture.minimal)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await pasteboard.png == Fixture.minimal)
        #expect(await pasteboard.writeCount == 0)
        #expect(outcome == .unchanged(size: Fixture.minimal.count, reason: .alreadyOptimal))
    }

    @Test func nothingHappensWhenThereIsNoPNG() async {
        let pasteboard = FakePasteboard(png: nil)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await pasteboard.png == nil)
        #expect(await pasteboard.writeCount == 0)
        #expect(outcome == .noImage)
    }

    @Test func corruptPNGDataIsLeftUntouchedAndTheEngineErrorIsKept() async throws {
        let corrupt = Data("not really a png".utf8)
        let pasteboard = FakePasteboard(png: corrupt)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await pasteboard.png == corrupt)
        #expect(await pasteboard.writeCount == 0)
        guard case let .failed(reason) = outcome else {
            Issue.record("expected .failed, got \(outcome)")
            return
        }
        #expect(!reason.isEmpty)
    }

    @Test func aNewCopyDuringOptimizationIsNotOverwritten() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)
        await pasteboard.copyAfterRead(Fixture.minimal)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await pasteboard.png == Fixture.minimal)
        #expect(await pasteboard.writeCount == 0)
        #expect(outcome == .clipboardChanged)
    }

    @Test func automaticRunSkipsWhatThePolicySkipsWithoutTouchingTheClipboard() async {
        let pasteboard = FakePasteboard(
            png: Fixture.compressible, types: [["public.png", "org.nspasteboard.ConcealedType"]]
        )

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy())
            .runAutomatic(sourceApp: "com.example.Passwords", rules: ClipboardRules(), quality: .balanced)

        #expect(outcome == .skipped(.concealed))
        #expect(await pasteboard.png == Fixture.compressible)
        #expect(await pasteboard.writeCount == 0)
    }

    @Test func automaticRunOptimizesWhatThePolicyAllows() async throws {
        let pasteboard = FakePasteboard(png: Fixture.compressible)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy())
            .runAutomatic(sourceApp: "com.apple.Preview", rules: ClipboardRules(), quality: .balanced)

        let written = try #require(await pasteboard.png)
        #expect(outcome == .replaced(before: Fixture.compressible.count, after: written.count))
    }

    @Test func automaticRunLeavesACopyMadeAfterThePolicyCheckAlone() async {
        let pasteboard = FakePasteboard(png: Fixture.minimal)
        await pasteboard.copyAfterTypes(Fixture.compressible)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy())
            .runAutomatic(sourceApp: "com.apple.Preview", rules: ClipboardRules(), quality: .balanced)

        #expect(outcome == .clipboardChanged)
        #expect(await pasteboard.png == Fixture.compressible)
        #expect(await pasteboard.writeCount == 0)
    }

    @Test func theEnginesReasonForLeavingTheImageIsKept() async {
        for reason in [UnchangedReason.alreadyOptimal, .outOfTime, .encodeFailed, .hdr] {
            let pasteboard = FakePasteboard(png: Fixture.compressible)

            let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: Unchanged(reason: reason), clock: TestClock(), metadata: MetadataPolicy())
                .run(quality: .balanced)

            #expect(outcome == .unchanged(size: Fixture.compressible.count, reason: reason))
            #expect(await pasteboard.writeCount == 0)
        }
    }

    /// The design's form, "Shrunk 2.4 MB → 380 KB (−84%)", with the capsule's rounding.
    @Test func theStatusLineShowsBothSizesAndThePercentChange() {
        #expect(ClipboardOutcome.replaced(before: 2_400_000, after: 380_000).summary == "Shrunk 2.4 MB → 380 KB (−84%)")
        #expect(ClipboardOutcome.replaced(before: 1_000_000, after: 999_000).summary == "Shrunk 1 MB → 999 KB (−1%)")
    }

    @Test func theStatusLineSaysWhyTheImageWasLeftAsIs() {
        #expect(ClipboardOutcome.unchanged(size: 1, reason: .alreadyOptimal).summary
            == "Already optimal; clipboard left as is")
        #expect(ClipboardOutcome.unchanged(size: 1, reason: .outOfTime).summary
            == "Ran out of time; clipboard left as is")
        #expect(ClipboardOutcome.unchanged(size: 1, reason: .encodeFailed).summary
            == "Could not encode a smaller image; clipboard left as is")
        #expect(ClipboardOutcome.unchanged(size: 1, reason: .hdr).summary == "HDR image; clipboard left as is")
        #expect(ClipboardOutcome.hdrMetadataRemoved(size: 1).summary == "HDR image; metadata removed")
        #expect(ClipboardOutcome.hdrFlattened(size: 1).summary == "HDR image; metadata removed, HDR lost")
        #expect(ClipboardOutcome.replaced(before: 1_000, after: 1_000).summary == "Metadata removed; same size")
    }

    @Test func aJPEGIsReplacedWithASmallerJPEG() async throws {
        let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy())
            .runAutomatic(sourceApp: "com.apple.Preview", rules: ClipboardRules(), quality: .smallest)

        let written = try #require(await pasteboard.image)
        #expect(await pasteboard.imageType == .jpeg)
        #expect(written.starts(with: [0xFF, 0xD8, 0xFF]))
        #expect(outcome == .replaced(before: Fixture.photoJPEG.count, after: written.count))
    }

    @Test func theChosenQualityReachesTheEngine() async {
        let engine = QualitySpy()

        _ = await ClipboardOptimizer(pasteboard: FakePasteboard(png: Fixture.compressible), engine: engine, clock: TestClock(), metadata: MetadataPolicy())
            .run(quality: .lossless)
        _ = await ClipboardOptimizer(pasteboard: FakePasteboard(png: Fixture.compressible), engine: engine, clock: TestClock(), metadata: MetadataPolicy())
            .runAutomatic(sourceApp: nil, rules: ClipboardRules(), quality: .smallest)

        #expect(await engine.qualities == [.lossless, .smallest])
    }

    @Test func aPresetRuleForTheSourceAppReachesTheEngineInsteadOfTheGlobalPreset() async {
        let engine = QualitySpy()
        let rules = ClipboardRules(apps: [AppRule(bundleID: "com.example.Design", name: "Design", action: .preset(.lossless))])

        _ = await ClipboardOptimizer(pasteboard: FakePasteboard(png: Fixture.compressible), engine: engine, clock: TestClock(), metadata: MetadataPolicy())
            .runAutomatic(sourceApp: "com.example.Design", rules: rules, quality: .smallest)

        #expect(await engine.qualities == [.lossless])
    }

    @Test func aSkipRuleLeavesTheClipboardUntouched() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)
        let rules = ClipboardRules(apps: [AppRule(bundleID: "com.example.Design", name: "Design", action: .skip)])

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy())
            .runAutomatic(sourceApp: "com.example.Design", rules: rules, quality: .balanced)

        #expect(outcome == .skipped(.ignoredSourceApp("Design")))
        #expect(outcome.summary == "Skipped: Design rule")
        #expect(await pasteboard.png == Fixture.compressible)
        #expect(await pasteboard.writeCount == 0)
    }

    @Test func aCancelledRunWritesNothing() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)

        let task = Task { await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced) }
        task.cancel()
        let outcome = await task.value

        #expect(outcome == .cancelled)
        #expect(await pasteboard.png == Fixture.compressible)
        #expect(await pasteboard.writeCount == 0)
    }

    // MARK: Two tiers (#28)

    @Test func theFastResultGoesFirstAndASmallerFinalResultReplacesIt() async {
        let original = pngBytes(100)
        let pasteboard = FakePasteboard(png: original)
        let engine = TwoTierEngine(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false))

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await pasteboard.writes == [pngBytes(60), pngBytes(30)])
        #expect(await engine.finalInputs == [original])
        #expect(outcome == .replaced(before: 100, after: 30))
    }

    @Test func aCopyMadeBetweenTheTiersIsNotOverwritten() async {
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let engine = TwoTierEngine(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false), beforeFinal: {
            await pasteboard.copy(Fixture.minimal)
        })

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await pasteboard.png == Fixture.minimal)
        #expect(await pasteboard.writes == [pngBytes(60)])
        #expect(outcome == .replaced(before: 100, after: 60))
    }

    @Test func pausingDuringTheFinalSearchWritesNothingMore() async {
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let (searching, started) = AsyncStream.makeStream(of: Void.self)
        let engine = TwoTierEngine(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false), beforeFinal: {
            started.yield()
            // Like a helper whose answer arrives after the pause.
            try? await Task.sleep(for: .seconds(60))
        })

        let task = Task { await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced) }
        for await _ in searching { break }
        task.cancel()
        let outcome = await task.value

        #expect(await pasteboard.writes == [pngBytes(60)])
        #expect(outcome == .replaced(before: 100, after: 60))
    }

    @Test func aFinalResultNoSmallerThanTheFastOneIsDropped() async {
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let engine = TwoTierEngine(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(70), transparent: false))

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await pasteboard.writes == [pngBytes(60)])
        #expect(outcome == .replaced(before: 100, after: 60))
    }

    @Test func whenNothingFastIsSmallerOnlyTheFinalResultIsWritten() async {
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let engine = TwoTierEngine(fast: .unchanged(.alreadyOptimal), final: .changed(pngBytes(30), transparent: false))

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await pasteboard.writes == [pngBytes(30)])
        #expect(outcome == .replaced(before: 100, after: 30))
    }

    @Test func theFinalWritePromisesEveryFormatFromTheOriginal() async throws {
        let original = pngBytes(100)
        let pasteboard = FakePasteboard(png: original)
        let engine = TwoTierEngine(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false))

        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, pasteContext: PasteContext { nil }, clock: TestClock(), metadata: MetadataPolicy())
            .run(quality: .balanced)

        let promise = try #require(await pasteboard.promise)
        #expect(promise.original == original)
        #expect(promise.data(for: .png) == pngBytes(30))
    }

    @Test func theFinalSearchGetsOnlyTheTimeLeftSinceTheCopy() async {
        let clock = TestClock()
        let engine = TwoTierEngine(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false), duringFast: {
            clock.advance(by: .milliseconds(400))
        })

        _ = await ClipboardOptimizer(pasteboard: FakePasteboard(png: pngBytes(100)), engine: engine, clock: clock, metadata: MetadataPolicy())
            .run(quality: .balanced)

        #expect(await engine.finalBudgets == [.milliseconds(600)])
    }

    @Test func withNoTimeLeftTheFastResultStands() async {
        let clock = TestClock()
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let engine = TwoTierEngine(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false), duringFast: {
            clock.advance(by: .seconds(1))
        })

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: clock, metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await engine.finalInputs.isEmpty)
        #expect(await pasteboard.writes == [pngBytes(60)])
        #expect(outcome == .replaced(before: 100, after: 60))
    }

    @Test func lessThanAMillisecondLeftIsNoTimeLeft() async {
        let clock = TestClock()
        let engine = TwoTierEngine(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false), duringFast: {
            clock.advance(by: .seconds(1) - .microseconds(500))
        })

        let outcome = await ClipboardOptimizer(pasteboard: FakePasteboard(png: pngBytes(100)), engine: engine, clock: clock, metadata: MetadataPolicy())
            .run(quality: .balanced)

        #expect(await engine.finalInputs.isEmpty)
        #expect(outcome == .replaced(before: 100, after: 60))
    }

        @Test func aNewCopyCancelsTheFinalSearch() async {
        let clock = TestClock()
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let (searching, started) = AsyncStream.makeStream(of: Void.self)
        let engine = TwoTierEngine(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false), beforeFinal: {
            started.yield()
            try? await Task.sleep(for: .seconds(60))
        })

        let task = Task { await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: clock, metadata: MetadataPolicy()).run(quality: .balanced) }
        for await _ in searching { break }
        await pasteboard.copy(Fixture.minimal)
        await clock.untilSomethingSleeps()
        clock.advance(by: ClipboardOptimizer.copyCheckInterval)
        let outcome = await task.value

        #expect(await engine.finalSawCancellation)
        #expect(await pasteboard.png == Fixture.minimal)
        #expect(await pasteboard.writes == [pngBytes(60)])
        #expect(outcome == .replaced(before: 100, after: 60))
    }

    @Test func aFailedFastTierStillRunsTheFinalSearch() async {
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let engine = TwoTierEngine(fast: .unchanged(.alreadyOptimal), fastFails: .timedOut, final: .changed(pngBytes(30), transparent: false))

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy()).run(quality: .balanced)

        #expect(await pasteboard.writes == [pngBytes(30)])
        #expect(outcome == .replaced(before: 100, after: 30))
    }

    /// Settings > Advanced reaches every engine request: the fast tier, the final search and the
    /// formats made for a paste.
    @Test func everyRequestTakesTheMetadataSettings() async throws {
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let engine = TwoTierEngine(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false))
        let policy = MetadataPolicy(removeLocation: false, keepOther: true)

        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, pasteContext: PasteContext { nil }, clock: TestClock(), metadata: policy)
            .run(quality: .balanced)
        let promise = try #require(await pasteboard.promise)
        _ = promise.data(for: .jpeg)

        // The fast tier, the final search, then the warmed formats and the JPEG.
        let requests = await engine.metadata
        #expect(requests.count > 3)
        #expect(requests.allSatisfy { $0 == policy })
    }

    /// With other metadata kept, the engine blanks the GPS data where it is: a changed image of
    /// the same size, which must still reach the clipboard.
    @Test func aSameSizeResultIsWritten() async {
        let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)
        var blanked = Fixture.photoJPEG
        blanked[blanked.count - 3] ^= 0xFF
        let engine = TwoTierEngine(fast: .unchanged(.alreadyOptimal), final: .changed(blanked, transparent: false))

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy())
            .run(quality: .balanced)

        #expect(await pasteboard.writes == [blanked])
        #expect(outcome == .replaced(before: Fixture.photoJPEG.count, after: Fixture.photoJPEG.count))
    }

    @Test func anHDRImageWithItsLocationRemovedIsWritten() async {
        let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)
        var blanked = Fixture.photoJPEG
        blanked[blanked.count - 3] ^= 0xFF
        let engine = TwoTierEngine(fast: .unchanged(.alreadyOptimal), final: .hdrMetadataRemoved(blanked))

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy())
            .run(quality: .balanced)

        #expect(await pasteboard.writes == [blanked])
        #expect(outcome == .hdrMetadataRemoved(size: Fixture.photoJPEG.count))
    }

    /// Removing the metadata took the gain map with it: the image is written, and the outcome
    /// says it is no longer HDR.
    @Test func anHDRImageThatLostItsGainMapIsWrittenAndSaysSo() async {
        let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)
        var blanked = Fixture.photoJPEG
        blanked[blanked.count - 3] ^= 0xFF
        let engine = TwoTierEngine(fast: .hdrFlattened(blanked), final: .hdrFlattened(blanked))

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy())
            .run(quality: .balanced)

        #expect(await pasteboard.writes == [blanked])
        #expect(outcome == .hdrFlattened(size: Fixture.photoJPEG.count))
    }

    /// A JPEG has no fast lossless step, so with every metadata kept the fast tier has nothing to do.
    @Test func aJPEGSkipsTheFastTierWhenEveryMetadataIsKept() async {
        let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)
        let engine = TwoTierEngine(fast: .unchanged(.alreadyOptimal), final: .changed(pngBytes(30), transparent: false))

        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy(removeLocation: false, keepOther: true))
            .run(quality: .balanced)

        #expect(await engine.fastCalls == 0)
        #expect(await pasteboard.writes == [pngBytes(30)])
    }

    /// The fast tier removes a JPEG's metadata, so the copy never keeps its location while the
    /// final search runs, or when the search finds nothing or has no time.
    @Test func aJPEGGetsItsMetadataRemovedInTheFastTier() async {
        var stripped = Fixture.photoJPEG
        stripped.removeLast(10)
        for final in [OptimizeOutcome.unchanged(.encodeFailed), .changed(Fixture.photoJPEG, transparent: false)] {
            let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)
            let engine = TwoTierEngine(fast: .changed(stripped, transparent: false), final: final)

            let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: TestClock(), metadata: MetadataPolicy())
                .run(quality: .balanced)

            #expect(await engine.fastCalls == 1)
            #expect(await pasteboard.writes == [stripped])
            #expect(outcome == .replaced(before: Fixture.photoJPEG.count, after: stripped.count))
        }
    }

    @Test func anHDRJPEGGetsItsLocationRemovedInTheFastTierWhenNoTimeIsLeft() async {
        let clock = TestClock()
        let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)
        var blanked = Fixture.photoJPEG
        blanked[blanked.count - 3] ^= 0xFF
        let engine = TwoTierEngine(fast: .hdrMetadataRemoved(blanked), final: .hdrMetadataRemoved(blanked), duringFast: {
            clock.advance(by: .seconds(1))
        })

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: clock, metadata: MetadataPolicy())
            .run(quality: .balanced)

        #expect(await engine.finalInputs.isEmpty)
        #expect(await pasteboard.writes == [blanked])
        #expect(outcome == .hdrMetadataRemoved(size: Fixture.photoJPEG.count))
    }

    @Test(arguments: [true, false])
    func theEnginesTransparencyDecidesWhetherAPNGIsPromisedAsAJPEG(transparent: Bool) async {
        let promised: [ImageType] = transparent ? [.png] : [.png, .jpeg]
        for (fast, final) in [
            (OptimizeOutcome.changed(pngBytes(60), transparent: transparent), OptimizeOutcome.unchanged(.alreadyOptimal)),
            (.unchanged(.alreadyOptimal), .changed(pngBytes(30), transparent: transparent)),
        ] {
            let pasteboard = FakePasteboard(png: pngBytes(100))
            let engine = TwoTierEngine(fast: fast, final: final)

            _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, pasteContext: PasteContext { nil }, clock: TestClock(), metadata: MetadataPolicy())
                .run(quality: .balanced)

            #expect(await pasteboard.promise?.promisedTypes == promised)
        }
    }

    @Test func warmingStartsBeforeEachPasteboardWrite() async {
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let engine = TwoTierEngine(fast: .changed(pngBytes(60), transparent: false), final: .changed(pngBytes(30), transparent: false))
        let startedAtWrite = Mutex<[Int]>([])
        await pasteboard.onWrite { promise in
            // Ends every conversion started so far, so the engine has seen them.
            await promise?.prepared()
            let started = await engine.conversions
            startedAtWrite.withLock { $0.append(started) }
        }

        // A clock that stands still: on the wall clock, a loaded machine could spend the budget
        // before the final search, and the run would end with one write.
        _ = await ClipboardOptimizer(
            pasteboard: pasteboard, engine: engine, pasteContext: PasteContext { nil }, clock: TestClock(), metadata: MetadataPolicy()
        )
            .run(quality: .balanced)

        let counts = startedAtWrite.withLock { $0 }
        #expect(counts.count == 2)
        #expect(counts.first.map { $0 > 0 } == true)
        #expect(counts.last.map { $0 > counts[0] } == true)
    }

    @Test func aWriteRefusedForANewCopyStopsItsWarming() async throws {
        let pasteboard = FakePasteboard(png: pngBytes(100))
        await pasteboard.copyAfterRead(pngBytes(90))
        let engine = TwoTierEngine(
            fast: .changed(pngBytes(60), transparent: false), final: .unchanged(.alreadyOptimal), conversionsWaitForCancellation: true
        )

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, pasteContext: PasteContext { nil }, clock: TestClock(), metadata: MetadataPolicy())
            .run(quality: .balanced)

        #expect(outcome == .clipboardChanged)
        func counts() async -> (started: Int, cancelled: Int) {
            (await engine.conversions, await engine.cancelledConversions)
        }
        let deadline = ContinuousClock.now + .seconds(2)
        var (started, cancelled) = await counts()
        while started == 0 || cancelled < started, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            (started, cancelled) = await counts()
        }
        #expect(started > 0)
        #expect(cancelled == started)
    }
}
