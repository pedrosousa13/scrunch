import Foundation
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

    func replaceImage(_ data: Data, type: ImageType, promising: PromisedFormats?, ifChangeCountIs expected: Int) -> Int? {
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

    func optimize(_ image: Data, quality: QualityPreset, budget: Duration) async throws(EngineFailure) -> OptimizeOutcome {
        .unchanged(reason)
    }

    func optimizeFast(_ image: Data) async throws(EngineFailure) -> OptimizeOutcome {
        .unchanged(reason)
    }

    func convert(_ image: Data, to format: ImageType, quality: QualityPreset) async throws(EngineFailure) -> Data {
        fatalError("not used")
    }

    func isOpaque(_ image: Data) async throws(EngineFailure) -> Bool {
        fatalError("not used")
    }

    func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage {
        fatalError("not used")
    }
}

/// Records the quality of each request, and answers like the real engine.
actor QualitySpy: Engine {
    private(set) var qualities: [QualityPreset] = []

    func optimize(_ image: Data, quality: QualityPreset, budget: Duration) async throws(EngineFailure) -> OptimizeOutcome {
        qualities.append(quality)
        return try await LocalEngine().optimize(image, quality: quality)
    }

    nonisolated func optimizeFast(_ image: Data) async throws(EngineFailure) -> OptimizeOutcome {
        try await LocalEngine().optimizeFast(image)
    }

    nonisolated func convert(_ image: Data, to format: ImageType, quality: QualityPreset) async throws(EngineFailure) -> Data {
        fatalError("not used")
    }

    nonisolated func isOpaque(_ image: Data) async throws(EngineFailure) -> Bool {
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
    private(set) var opaqueChecks = 0

    init(
        fast: OptimizeOutcome, fastFails: EngineFailure? = nil, final: OptimizeOutcome,
        duringFast: @escaping @Sendable () async -> Void = {},
        beforeFinal: @escaping @Sendable () async -> Void = {}
    ) {
        self.fast = fast
        self.fastFails = fastFails
        self.final = final
        self.duringFast = duringFast
        self.beforeFinal = beforeFinal
    }

    func optimizeFast(_ image: Data) async throws(EngineFailure) -> OptimizeOutcome {
        fastCalls += 1
        await duringFast()
        if let fastFails { throw fastFails }
        return fast
    }

    func optimize(_ image: Data, quality: QualityPreset, budget: Duration) async throws(EngineFailure) -> OptimizeOutcome {
        finalInputs.append(image)
        finalBudgets.append(budget)
        await beforeFinal()
        if Task.isCancelled { finalSawCancellation = true }
        return final
    }

    nonisolated func convert(_ image: Data, to format: ImageType, quality: QualityPreset) async throws(EngineFailure) -> Data {
        image
    }

    func isOpaque(_ image: Data) async throws(EngineFailure) -> Bool {
        opaqueChecks += 1
        return true
    }

    nonisolated func decode(_ image: Data) async throws(EngineFailure) -> DecodedImage {
        fatalError("not used")
    }
}

/// Stand-ins for engine output: PNGs only in name, of a given size.
private func pngBytes(_ count: Int) -> Data { Data(repeating: 1, count: count) }

@Suite struct ClipboardOptimizerTests {
    @Test func pngIsReplacedWhenTheEngineShrinksIt() async throws {
        let pasteboard = FakePasteboard(png: Fixture.compressible)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine()).run(quality: .balanced)

        let written = try #require(await pasteboard.png)
        #expect(written.count < Fixture.compressible.count)
        #expect(await pasteboard.writeCount == 1)
        #expect(outcome == .replaced(before: Fixture.compressible.count, after: written.count))
    }

    @Test func everyFormatIsPromisedFromTheOriginalWhenAPasteContextIsGiven() async throws {
        let pasteboard = FakePasteboard(png: Fixture.compressible)
        let context = PasteContext { nil }

        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine(), pasteContext: context).run(quality: .balanced)

        let promise = try #require(await pasteboard.promise)
        #expect(promise.copied == .png)
        #expect(promise.promisedTypes == [.png, .jpeg])
        #expect(promise.data(for: .png) == (await pasteboard.png))
        #expect(promise.original == Fixture.compressible)
        #expect(promise.data(for: .jpeg)?.starts(with: [0xFF, 0xD8, 0xFF]) == true)
    }

    @Test func nothingIsPromisedWithoutAPasteContext() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)

        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine()).run(quality: .balanced)

        #expect(await pasteboard.writeCount == 1)
        #expect(await pasteboard.promise == nil)
    }

    @Test func pngIsLeftUntouchedWhenItDoesNotGetSmaller() async {
        let pasteboard = FakePasteboard(png: Fixture.minimal)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine()).run(quality: .balanced)

        #expect(await pasteboard.png == Fixture.minimal)
        #expect(await pasteboard.writeCount == 0)
        #expect(outcome == .unchanged(size: Fixture.minimal.count, reason: .alreadyOptimal))
    }

    @Test func nothingHappensWhenThereIsNoPNG() async {
        let pasteboard = FakePasteboard(png: nil)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine()).run(quality: .balanced)

        #expect(await pasteboard.png == nil)
        #expect(await pasteboard.writeCount == 0)
        #expect(outcome == .noImage)
    }

    @Test func corruptPNGDataIsLeftUntouchedAndTheEngineErrorIsKept() async throws {
        let corrupt = Data("not really a png".utf8)
        let pasteboard = FakePasteboard(png: corrupt)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine()).run(quality: .balanced)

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

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine()).run(quality: .balanced)

        #expect(await pasteboard.png == Fixture.minimal)
        #expect(await pasteboard.writeCount == 0)
        #expect(outcome == .clipboardChanged)
    }

    @Test func automaticRunSkipsWhatThePolicySkipsWithoutTouchingTheClipboard() async {
        let pasteboard = FakePasteboard(
            png: Fixture.compressible, types: [["public.png", "org.nspasteboard.ConcealedType"]]
        )

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine())
            .runAutomatic(sourceApp: "com.example.Passwords", rules: ClipboardRules(), quality: .balanced)

        #expect(outcome == .skipped(.concealed))
        #expect(await pasteboard.png == Fixture.compressible)
        #expect(await pasteboard.writeCount == 0)
    }

    @Test func automaticRunOptimizesWhatThePolicyAllows() async throws {
        let pasteboard = FakePasteboard(png: Fixture.compressible)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine())
            .runAutomatic(sourceApp: "com.apple.Preview", rules: ClipboardRules(), quality: .balanced)

        let written = try #require(await pasteboard.png)
        #expect(outcome == .replaced(before: Fixture.compressible.count, after: written.count))
    }

    @Test func automaticRunLeavesACopyMadeAfterThePolicyCheckAlone() async {
        let pasteboard = FakePasteboard(png: Fixture.minimal)
        await pasteboard.copyAfterTypes(Fixture.compressible)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine())
            .runAutomatic(sourceApp: "com.apple.Preview", rules: ClipboardRules(), quality: .balanced)

        #expect(outcome == .clipboardChanged)
        #expect(await pasteboard.png == Fixture.compressible)
        #expect(await pasteboard.writeCount == 0)
    }

    @Test func theEnginesReasonForLeavingTheImageIsKept() async {
        for reason in [UnchangedReason.alreadyOptimal, .outOfTime, .encodeFailed] {
            let pasteboard = FakePasteboard(png: Fixture.compressible)

            let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: Unchanged(reason: reason))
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
    }

    @Test func aJPEGIsReplacedWithASmallerJPEG() async throws {
        let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine())
            .runAutomatic(sourceApp: "com.apple.Preview", rules: ClipboardRules(), quality: .smallest)

        let written = try #require(await pasteboard.image)
        #expect(await pasteboard.imageType == .jpeg)
        #expect(written.starts(with: [0xFF, 0xD8, 0xFF]))
        #expect(outcome == .replaced(before: Fixture.photoJPEG.count, after: written.count))
    }

    @Test func theChosenQualityReachesTheEngine() async {
        let engine = QualitySpy()

        _ = await ClipboardOptimizer(pasteboard: FakePasteboard(png: Fixture.compressible), engine: engine)
            .run(quality: .lossless)
        _ = await ClipboardOptimizer(pasteboard: FakePasteboard(png: Fixture.compressible), engine: engine)
            .runAutomatic(sourceApp: nil, rules: ClipboardRules(), quality: .smallest)

        #expect(await engine.qualities == [.lossless, .smallest])
    }

    @Test func aPresetRuleForTheSourceAppReachesTheEngineInsteadOfTheGlobalPreset() async {
        let engine = QualitySpy()
        let rules = ClipboardRules(apps: [AppRule(bundleID: "com.example.Design", name: "Design", action: .preset(.lossless))])

        _ = await ClipboardOptimizer(pasteboard: FakePasteboard(png: Fixture.compressible), engine: engine)
            .runAutomatic(sourceApp: "com.example.Design", rules: rules, quality: .smallest)

        #expect(await engine.qualities == [.lossless])
    }

    @Test func aSkipRuleLeavesTheClipboardUntouched() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)
        let rules = ClipboardRules(apps: [AppRule(bundleID: "com.example.Design", name: "Design", action: .skip)])

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine())
            .runAutomatic(sourceApp: "com.example.Design", rules: rules, quality: .balanced)

        #expect(outcome == .skipped(.ignoredSourceApp("Design")))
        #expect(outcome.summary == "Skipped: Design rule")
        #expect(await pasteboard.png == Fixture.compressible)
        #expect(await pasteboard.writeCount == 0)
    }

    @Test func aCancelledRunWritesNothing() async {
        let pasteboard = FakePasteboard(png: Fixture.compressible)

        let task = Task { await ClipboardOptimizer(pasteboard: pasteboard, engine: LocalEngine()).run(quality: .balanced) }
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
        let engine = TwoTierEngine(fast: .smaller(pngBytes(60)), final: .smaller(pngBytes(30)))

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine).run(quality: .balanced)

        #expect(await pasteboard.writes == [pngBytes(60), pngBytes(30)])
        #expect(await engine.finalInputs == [original])
        #expect(outcome == .replaced(before: 100, after: 30))
    }

    @Test func aCopyMadeBetweenTheTiersIsNotOverwritten() async {
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let engine = TwoTierEngine(fast: .smaller(pngBytes(60)), final: .smaller(pngBytes(30)), beforeFinal: {
            await pasteboard.copy(Fixture.minimal)
        })

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine).run(quality: .balanced)

        #expect(await pasteboard.png == Fixture.minimal)
        #expect(await pasteboard.writes == [pngBytes(60)])
        #expect(outcome == .replaced(before: 100, after: 60))
    }

    @Test func pausingDuringTheFinalSearchWritesNothingMore() async {
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let (searching, started) = AsyncStream.makeStream(of: Void.self)
        let engine = TwoTierEngine(fast: .smaller(pngBytes(60)), final: .smaller(pngBytes(30)), beforeFinal: {
            started.yield()
            // Like a helper whose answer arrives after the pause.
            try? await Task.sleep(for: .seconds(60))
        })

        let task = Task { await ClipboardOptimizer(pasteboard: pasteboard, engine: engine).run(quality: .balanced) }
        for await _ in searching { break }
        task.cancel()
        let outcome = await task.value

        #expect(await pasteboard.writes == [pngBytes(60)])
        #expect(outcome == .replaced(before: 100, after: 60))
    }

    @Test func aFinalResultNoSmallerThanTheFastOneIsDropped() async {
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let engine = TwoTierEngine(fast: .smaller(pngBytes(60)), final: .smaller(pngBytes(70)))

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine).run(quality: .balanced)

        #expect(await pasteboard.writes == [pngBytes(60)])
        #expect(outcome == .replaced(before: 100, after: 60))
    }

    @Test func whenNothingFastIsSmallerOnlyTheFinalResultIsWritten() async {
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let engine = TwoTierEngine(fast: .unchanged(.alreadyOptimal), final: .smaller(pngBytes(30)))

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine).run(quality: .balanced)

        #expect(await pasteboard.writes == [pngBytes(30)])
        #expect(outcome == .replaced(before: 100, after: 30))
    }

    @Test func theFinalWritePromisesEveryFormatFromTheOriginal() async throws {
        let original = pngBytes(100)
        let pasteboard = FakePasteboard(png: original)
        let engine = TwoTierEngine(fast: .smaller(pngBytes(60)), final: .smaller(pngBytes(30)))

        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, pasteContext: PasteContext { nil })
            .run(quality: .balanced)

        let promise = try #require(await pasteboard.promise)
        #expect(promise.original == original)
        #expect(promise.data(for: .png) == pngBytes(30))
    }

    @Test func theFinalSearchGetsOnlyTheTimeLeftSinceTheCopy() async {
        let clock = TestClock()
        let engine = TwoTierEngine(fast: .smaller(pngBytes(60)), final: .smaller(pngBytes(30)), duringFast: {
            clock.advance(by: .milliseconds(400))
        })

        _ = await ClipboardOptimizer(pasteboard: FakePasteboard(png: pngBytes(100)), engine: engine, clock: clock)
            .run(quality: .balanced)

        #expect(await engine.finalBudgets == [.milliseconds(600)])
    }

    @Test func withNoTimeLeftTheFastResultStands() async {
        let clock = TestClock()
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let engine = TwoTierEngine(fast: .smaller(pngBytes(60)), final: .smaller(pngBytes(30)), duringFast: {
            clock.advance(by: .seconds(1))
        })

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: clock).run(quality: .balanced)

        #expect(await engine.finalInputs.isEmpty)
        #expect(await pasteboard.writes == [pngBytes(60)])
        #expect(outcome == .replaced(before: 100, after: 60))
    }

    @Test func lessThanAMillisecondLeftIsNoTimeLeft() async {
        let clock = TestClock()
        let engine = TwoTierEngine(fast: .smaller(pngBytes(60)), final: .smaller(pngBytes(30)), duringFast: {
            clock.advance(by: .seconds(1) - .microseconds(500))
        })

        let outcome = await ClipboardOptimizer(pasteboard: FakePasteboard(png: pngBytes(100)), engine: engine, clock: clock)
            .run(quality: .balanced)

        #expect(await engine.finalInputs.isEmpty)
        #expect(outcome == .replaced(before: 100, after: 60))
    }

        @Test func aNewCopyCancelsTheFinalSearch() async {
        let clock = TestClock()
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let (searching, started) = AsyncStream.makeStream(of: Void.self)
        let engine = TwoTierEngine(fast: .smaller(pngBytes(60)), final: .smaller(pngBytes(30)), beforeFinal: {
            started.yield()
            try? await Task.sleep(for: .seconds(60))
        })

        let task = Task { await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, clock: clock).run(quality: .balanced) }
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
        let engine = TwoTierEngine(fast: .unchanged(.alreadyOptimal), fastFails: .timedOut, final: .smaller(pngBytes(30)))

        let outcome = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine).run(quality: .balanced)

        #expect(await pasteboard.writes == [pngBytes(30)])
        #expect(outcome == .replaced(before: 100, after: 30))
    }

    @Test func aJPEGSkipsTheFastTier() async {
        let pasteboard = FakePasteboard(jpeg: Fixture.photoJPEG)
        let engine = TwoTierEngine(fast: .unchanged(.alreadyOptimal), final: .smaller(pngBytes(30)))

        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine).run(quality: .balanced)

        #expect(await engine.fastCalls == 0)
        #expect(await pasteboard.writes == [pngBytes(30)])
    }

    @Test func opacityIsCheckedOnceForBothWrites() async {
        let pasteboard = FakePasteboard(png: pngBytes(100))
        let engine = TwoTierEngine(fast: .smaller(pngBytes(60)), final: .smaller(pngBytes(30)))

        _ = await ClipboardOptimizer(pasteboard: pasteboard, engine: engine, pasteContext: PasteContext { nil })
            .run(quality: .balanced)

        #expect(await pasteboard.writes.count == 2)
        #expect(await engine.opaqueChecks == 1)
    }
}
